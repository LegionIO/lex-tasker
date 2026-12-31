# lex-tasker

Task persistence and routing for [LegionIO](https://github.com/LegionIO/LegionIO). Tasker creates relationship children, publishes delayed work, records status updates, and performs task housekeeping. Business functions execute at their registered destinations.

## Installation

```sh
gem install lex-tasker
```

Tasker needs the shared `Legion::Data::Model` lifecycle and connected transport. It never opens a machine-local store. Data owns the database adapter and connection settings. Run Data and extension migrations before starting the actors. The standalone lookup client does not require the host.

The 0.4.16 candidate requires Data 1.11.24. That Data release is pending; CI selects the verified [Data #94](https://github.com/LegionIO/legion-data/pull/94) commit `792aa653886bd35114aa4066f244705b51bf33b8` through the official companion input. Publish Data before releasing this Tasker version.

`LEGION_MODE=lite` selects in-process transport. That transport is not durable and does not replace task persistence.

## Saved routing

A registered source function selects active relationships with active, remotely invocable destinations. The ordinary relationship type is `chain`. A relationship may start a chain when `allow_new_chains` is true; otherwise its saved chain must match the incoming chain. Each relationship and result has a separate child identity.

Tasker preserves the saved conditions, transformation, engine, schema, engine options, target and delay. Conditions run before transformation. A transformation-only child starts at the transformer; a child with neither stage goes directly to its registered runner. The runner's routing key takes precedence over its exchange and queue prefix. Tasker does not classify business results or call another extension to decide whether a relationship may run.

New children persist the result as `Task.function_args`. The dispatch envelope keeps the original invocation in `options.function_args`, the result in `options.results`, and the destination arguments in `options.args`. Tenant, parent, root, relationship, chain and depth metadata travel through the native protocol. A child's deadline is the earliest supplied parent or message deadline. Parent execution ownership is not transferred to the child.

Arrays retain result fanout. Depth and fanout limits are checked before inserting children. Untracked polls remain supported, without a persistent parent-based replay key.

## Publication and retained history

Children first enter `task.delayed` with their original saved `{ message_type:, options: }` envelope. A zero delay permits immediate publication. A conditional status update claims an existing pending row before `publish!`; concurrent publishers of that row cannot both claim it.

Tracked redeliveries reuse an existing child, including terminal children. A task key is not a universal exactly-once guarantee for concurrent first creation. Applications performing external effects must remain idempotent.

A known preparation failure or a definite `unroutable` or `nacked` rejection can return the same child to delayed status if no destination has advanced it. Confirmation timeouts, spooled messages and interrupted publications retain the queued claim. Parent redelivery and delayed polling do not send that child again. Database and broker operations are independent: queued status alone does not prove execution.

The delayed fetch and wake use bounded eligible-work queries. Future work waits until its original delay is due. Cancellation and expiry may end the wait earlier. Delivery rechecks the stored delay and deadlines. One unroutable destination does not prevent the rest of an eligible batch from being examined; the publication error is still raised.

Ordinary delayed reads cover all tenants in the bound shared store. Each task retains its saved tenant; the process tenant setting does not filter this fleet queue. Prior specialized reservations are not resumed. Historical numeric strings such as `"30"` remain valid delays under the same finite, nonnegative normalization as numeric values.

A selected unsupported relationship type returns `task.blocked`, `unsupported_relationship_type` and its relationship ID before any child is created or sent. Unsupported saved relationship types are reported and retained unchanged. Inert stored options remain on their original row; ordinary native options remain intact. Tasker does not reinterpret specialized historical types as ordinary work. Existing task IDs, payloads, lineage, receipts and uncertain send claims remain in place. Owners must qualify their receivers and saved routing before activating affected relationships; this release performs no conversion or replay.

Migrations 001 and 002 remain unchanged so existing schema receipts keep their meaning. Upgrade verifies readable historical delayed snapshots in place. Historical complete flat snapshots and canonical envelopes remain supported. A malformed snapshot fails with its task ID. The backup table is an existing shared-schema rollback journal owned through Data, not a second queue; upgrade does not manufacture backups or rewrite tasks.

## Status updates

`TaskUpdate` on `task.update` can update status, JSON fields and cancellation. A `task.running` update checks every supplied tenant, token and attempt against the saved task. Older messages that omit these fields retain their behavior on unclaimed tasks. Terminal rows cannot be rewound or have their saved arguments, payload or results replaced by a late update.

A typed terminal update supplies `runner_outcome: { runner_class:, function:, attempt_id: }`, with the attempt optional. Tasker verifies the registered runner and function before writing. A non-null saved tenant must exactly equal the supplied top-level `tenant_id`; absent, null or different tenants return `outcome_mismatch`. Existing null-tenant rows and untyped updates retain their behavior. Tasker never guesses missing scope.

Only a successful conditional update with matching refreshed identity and status can emit an existing process-local host outcome event. Ordinary callers use the native single-write operation; there is no application transaction or commit callback. Redelivery does not emit another outcome. Events contain identity, status and an optional validated lowercase `outcome_code`, never arguments, results or free-form errors. Observation failure is not permission to republish a task.

A separate `CheckSubtask` may specify `required_parent_status: 'task.completed'`. If the update and check arrive out of order, an unfinished parent raises for the subscription's normal retry policy. Failed or cancelled parents end the branch. When a relationship parent has saved results, the supplied result must match before children are created. Matching Arrays keep their distinct child identities.

## Runners and actors

Runner operations accept keyword arguments, tolerate extra context and return a Hash. Implementation helpers live outside runner modules.

| Runner | Operations |
|---|---|
| `CheckSubtask` | `check_subtasks(runner_class:, function:, **context)` |
| `FetchDelayed` | `fetch(now: Time.now, **)`, `push(now: Time.now, **)` |
| `Updater` | `update_status(task_id:, status: nil, **values)` |
| `TaskManager` | `expire_queued`, `purge_old` |
| `Log` | `add_log`, `delete_log`, `delete_task_logs`, `delete_node_logs`, `delete_all` |

These are ordinary task infrastructure subscriptions. Internal actors bypass business execution so persistence cannot prematurely complete the eventual target. The periodic wake uses the configured interval and only publishes a wake when eligible delayed work exists. No actor activates an application workflow.

`generate_task_id(function_id:, status: 'task.queued', **values)` is the task-manager subscription's persistence helper, outside the runner catalog. It maps `delay:` to seconds and accepts arguments and payload as Ruby values or serialized JSON.

`purge_old(age:)` measures days; `expire_queued(age:)` measures hours. `age_seconds:` takes precedence. Purge excludes active work and tasks referenced by schedule logs or occurrences. Queued expiry only changes a row whose selected status and cancellation state still match. Limits bound the work per invocation.

## Settings

Dynamic process policy comes from `Legion::Settings[:extensions][:tasker]`. Protocol statuses, message types, routes and metadata retain their native identities.

| Setting | Default |
|---|---:|
| `delayed_poll_interval_seconds` | `1` |
| `delayed_batch_size` | `100` |
| `default_delay_seconds` | `0` |
| `empty_templates` | `["", "{}", "[]", "null"]` |
| `execution.max_depth` | `100` |
| `execution.max_fanout` | `1000` |
| `housekeeping.purge_age_seconds` | `2678400` |
| `housekeeping.purge_limit` | `100` |
| `housekeeping.queued_age_seconds` | `3600` |
| `housekeeping.recovery_limit` | `10` |
| `housekeeping.queued_statuses` | `queued`, `conditioner_queued`, `transformer_queued` |
| `transport.fetch_delayed_expiration_ms` | `5000` |
| `transport.fetch_delayed_ttl_ms` | `1000` |

Transport owns publication policy under `transport.task_publication`. Tasker calls `publish!` without overriding it. Debug logs expose task IDs, selected stages and counts; routine actions use info and rejected or held work uses warn. Arguments, results and execution tokens are not logged.

## Standalone client

```ruby
require 'legion/extensions/tasker/client'
client = Legion::Extensions::Tasker::Client.new
trigger = client.find_trigger(runner_class: 'Example::Source', function: 'produce')
relationships = client.find_subtasks(trigger_id: trigger.fetch(:function_id)) if trigger
```

`Client.new(data_model:)` accepts a model namespace. `models_class` returns that namespace or the standard Data namespace. `find_delayed` returns an Array with target metadata. Existing `tasker_find_*` aliases remain available; `tasker_find_delayed` yields raw task hashes lazily.

## Development

The Gemfile uses guarded existing sibling or official CI companion directories when available; other dependencies resolve from published gems. Tests use native shared Data lifecycle with disposable storage and in-process transport. Run the full RSpec suite and RuboCop before publication. A local dependency does not establish a published release.

## License

MIT

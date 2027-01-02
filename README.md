# lex-tasker

Task persistence and routing for [LegionIO](https://github.com/LegionIO/LegionIO). Tasker creates relationship children, publishes delayed work, records status updates, and performs task housekeeping. Business functions execute at their registered destinations.

## Installation

```sh
gem install lex-tasker
```

Tasker needs the shared `Legion::Data::Model` lifecycle and connected transport. It never opens a machine-local store. Data owns the database adapter and connection settings. Run Data and extension migrations before starting the actors. The standalone lookup client does not require the host.

Tasker 0.4.23 requires published `legion-data` 1.11.29 or later and `legion-transport` 1.4.35 or later. Data supplies guarded bound writes and byte-safe Task updates on SQLite and PostgreSQL. CI runs the full suite against published dependencies, including an isolated PostgreSQL suite.

`LEGION_MODE=lite` selects in-process transport. That transport is not durable and does not replace task persistence.

## Saved routing

When a registered source function completes with relationship checks enabled, the host publishes `CheckSubtask`. Tasker selects persisted, active relationships with eligible destinations. The ordinary relationship type is `chain`. A named chain requires a complete saved entry binding at root admission. A completion message or `allow_new_chains` cannot add a named chain to an existing task. Legacy standalone relationships with no chain ID can still run with `allow_new_chains` and do not inherit a chain from the message. Each relationship and result has a separate child identity.

A local-only function can trigger children after its own completion. The source must have an active registration in scope, the original chain binding, a committed result and a matching `CheckSubtask`. Tasker requires remote eligibility for every fleet destination, including a root submitted for remote execution. Local entry points that suppress relationship checks cannot start this flow.

Scheduler creates the occurrence Task and publishes its ID to the registered source runner, through Transformer when configured. Tasker creates only the downstream children after source completion. The original Task remains their parent. Native `schedule_id`, `occurrence_id` and `definition_version` travel as opaque metadata. Tasker needs no Scheduler gem or access to its models.

Tasker preserves the saved conditions, transformation, engine, schema, engine options, target and delay. Conditions run before transformation. A fleet child with only a transformation starts at the transformer. With neither stage it goes directly to its registered queue. The runner's routing key takes precedence over its exchange and queue prefix.

The dispatch envelope keeps the original invocation in `options.function_args`, the result in `options.results`, and the child arguments in `options.args` and `Task.function_args`. Tenant, parent, root, relationship, chain and depth metadata travel through the native protocol. A child's deadline is the earliest supplied parent or message deadline. Parent execution ownership is not transferred to the child.

Arrays retain result fanout. New canonical payloads retain the actual `child_index`; readers can corroborate its existing parent/relationship/index digest without guessing an index for older rows. Depth and fanout limits are checked before inserting children. Untracked polls remain supported, without a persistent parent-based replay key.

### Bound local roots

The workload owner records its original invocation and calls Host `Ingress.submit_admitted_local_root`. Host resolves the declared origin against the active workflow. Its in-process call to `TaskManager.submit_local_root(function_id:, args:, context:, idempotency_key:)` stays outside the generated runner catalog. Tasker uses Host's `with_admission` to reopen the invocation reference and digest and compare the complete admission. The caller cannot select a chain, tenant or owner through business arguments.

Tasker requires an active source and an enabled outgoing chain relationship. It inserts a single bound root under the complete graph revision, retains the owner, tenant, binding and arguments, and schedules that ID on the Host local pool. A local-only or fleet-capable source can use this path. Dispatch rechecks the stored task and graph before Host opens the task. An accepted local submission reports `scheduled: true` and `published: false`. Check the task itself for the actual outcome. Duplicate submissions retain the original identity and never schedule another execution. An uncertain handoff requires reconciliation. A rejected root stays blocked and cannot enter the delayed child queue.

Tasker preserves the owner fields supplied by the verified Host admission. A local child inherits them from its saved parent. The completion message cannot replace them. Process ownership, principal source and authentication flags remain local. Fleet messages use the existing Transport metadata.

The source must commit the result used by `CheckSubtask`. Each saved relationship then determines its own delivery location. Ordinary standalone local operations continue to use their existing Host path.

### Local children

Only an installed relationship on a bound chain with `options.local_operation: true` selects local execution. This also works for a registered action that accepts fleet work. Omit the option or set it to `false` for normal fleet routing. Caller flags and failed broker deliveries cannot switch the location.

Local predicates require Conditioner with strict `Condition#validate_configuration!` and `#decision_trace` support. Conditioner 0.3.5 lacks this support. Invalid or unavailable rules hold delivery. A false predicate records `task.skipped`. For a mapping, the Transformer client applies `engine: jsonpath` to the stored input, for example `$.results.next`. The selection must yield a Hash. Without a mapping the parent result must itself be a Hash. Each optional stage is required only when configured.

Tasker stores a `local` envelope with the original binding, relationship snapshot and final arguments. The Tasker worker needs access to the registered local destination and a Host with `Legion::Dispatch.submit` and `Legion::Ingress.run_admitted_local_root(task_id:, args:)`. Confirm that the Host can reopen a queued **relationship child** before enabling local delivery. Older implementations accept only roots. Fleet work continues through the existing optional stages and broker.

Tasker rechecks the queued child before handing its ID and arguments to Host. A definite pool rejection allows another attempt on the same child. An uncertain handoff stays queued for owner reconciliation. Pool acceptance alone never completes the task.

## Publication and retained history

Pending children first enter `task.delayed` with their original saved `{ message_type:, options: }` envelope. A zero delay permits immediate delivery. A conditional status update claims an existing pending row before local submission or broker publication.

Tracked redeliveries reuse an existing child, including terminal children. A task key is not a universal exactly-once guarantee for concurrent first creation. Applications performing external effects must remain idempotent.

A known preparation failure or a definite `unroutable` or `nacked` rejection can return the same child to delayed status if no destination has advanced it. Confirmation timeouts, spooled messages and interrupted publications retain the queued claim. Parent redelivery and delayed polling do not send that child again. Database and broker operations are independent: queued status alone does not prove execution.

The delayed fetch and wake use bounded eligible-work queries. Future work waits until its original delay is due. Cancellation and expiry may end the wait earlier. Delivery rechecks the stored delay and deadlines. One unroutable destination does not prevent the rest of an eligible batch from being examined; the publication error is still raised.

Ordinary delayed reads cover all tenants in the bound shared store. Each task retains its saved tenant; the process tenant setting does not filter this fleet queue. Prior specialized reservations are not resumed. Historical numeric strings such as `"30"` remain valid delays under the same finite, nonnegative normalization as numeric values.

If an older child of a named relationship carries only the chain ID, delayed delivery and receiver pickup return `chain_binding_mismatch`. Tasker leaves the original row unchanged for the workflow owner to reconcile. The current graph cannot supply the missing admission record.

A selected unsupported relationship type returns `task.blocked`, `unsupported_relationship_type` and its relationship ID before any child is created or sent. Unknown envelope controls and unsupported saved types hold the original task unchanged. Business keys inside arguments and results remain opaque. Before activating an affected workflow, its owner must reconcile old publications, confirm the installed rules and validate destination receipts. Unrelated fleets need no optional workflow packages. Tasker does not reinterpret specialized historical types as ordinary work. Existing task IDs, payloads, lineage, receipts and uncertain send claims remain in place. Owners must qualify their receivers and saved routing before activating affected relationships; this release performs no conversion or replay.

Migrations 001 and 002 remain unchanged so existing schema receipts keep their meaning. Upgrade verifies readable historical delayed snapshots in place. Historical complete flat snapshots and canonical envelopes remain supported. A malformed snapshot fails with its task ID. The backup table is an existing shared-schema rollback journal owned through Data, not a second queue; upgrade does not manufacture backups or rewrite tasks.

## Bound graph readers and receiver claims

`TaskManager.graph_revision(chain_id:, tenant_id:)` hashes the complete persisted chain membership, including inactive edges, endpoint registrations, literal rules, options and routing controls. Native timestamps and function embeddings do not change it. Duplicate active chain names, missing endpoints and unsupported values return `graph_revision_unavailable`. This reader commits persisted Data fields; it does not claim coverage of process-only host definition overlays.

The in-process helper `TaskManager.next_assignment(task_id:, function_id:, relationship_id: nil)` projects the exact installed next action from the producing Task's retained binding and current matching graph. It returns `relationship` with native source/action IDs, rules and registered destination. Multiple eligible edges return `next_assignment_ambiguous`; missing or inactive evidence returns unavailable. It evaluates no condition and creates or publishes nothing. It stays outside runner routes and requires no project-domain dependency. A caller with no successor does not call it.

`TaskManager.submission(function_id:, tenant_id:, idempotency_key:, args:, entry_binding:)` reads the original retained Task across all statuses using the original submission key. It validates the original arguments, complete binding and saved target without sending. Matching retained native confirmation evidence returns `published: true`; missing evidence remains `published: nil, publication_status: :unknown`, including for a completed task. Missing or inaccessible original authority returns `submission_unavailable`, never permission to create or retry work.

`Updater.claim_execution(task_id:, function_id:, args:, context: {})` is a native operation immediately before destination execution. A conditional queued-to-running write saves fresh `attempt_id` and `execution_token` in `Task.payload[:execution]`. Only that original confirmed winner receives `may_execute: true`. Replay and lost responses never grant execution again. The saved canonical target, final arguments, tenant, lineage, binding, cancellation and deadline must match. Unsupported adapters return `execution_claim_unavailable` while ordinary work retains its existing behavior.

Bound fleet tasks require a receiver claim before completion. Claimed completion requires that exact attempt and token. Payload updates preserve the binding, publication evidence and execution record. Caller updates cannot manufacture these records or alter claimed canonical input. Host owns execution and status for local children through its admitted local entry point.

`TaskManager.submit(function_id:, args: {}, context: {}, idempotency_key:)` performs a first verified native bound admission. The context carries the original complete `entry_binding` and native metadata; business arguments cannot choose its chain. Corrected Data guarded writes create one retained root and claim its first publication against the complete installed graph. Exact prior admissions return their original identity and evidence without another send, including after current definitions change. Conflicting original arguments/binding return `idempotency_conflict`.

Direct submission creates a new root or returns its existing receipt. It cannot adopt a supplied Task ID. A root request with `context[:source]` set to `'scheduler'` returns `{ success: false, created: false, reason: :scheduler_owned_root }` before any write or publication, even if the ID was omitted. Use `submission` to read any retained bound receipt without resending.

Native RabbitMQ confirmation must match the saved message, correlation, physical exchange and route and commit to the same Task payload before publication is confirmed. Local acceptance, timeouts and missing evidence remain unknown. Correlated rejection and native encryption, payload-size or quota preparation refusals retain definite nonpublication without retrying the root. Bound children retain the complete original entry binding, installed edge snapshot, registered target commitment and actual index. Insertion and first-send claims use Data's native graph and parent predicates. Tasker verifies the same complete graph revision at first expansion, reuse and delayed delivery. A changed edge, newly enabled member or changed registered route holds new work without rewriting completed results.

Identity lasts only with the retained original authoritative Task. Recovery reads `submission` with the original key/arguments/binding; missing, moved or inaccessible authority is unavailable, never an instruction to create another Task, choose a new key or repeat an effect. This library starts no producer or managed pickup flow. Compatible status writers and actual Host pickup/remote custody remain separately qualified; no new remote claim path is supplied.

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
| `Updater` | `update_status(task_id:, status: nil, **values)`, `claim_execution(task_id:, function_id:, args:, context: {})` |
| `TaskManager` | `expire_queued`, `purge_old`, `graph_revision(chain_id:, tenant_id:)`, `submit(function_id:, args: {}, context: {}, idempotency_key:)`, `submission(function_id:, tenant_id:, idempotency_key:, args:, entry_binding:)` |
| `Log` | `add_log`, `delete_log`, `delete_task_logs`, `delete_node_logs`, `delete_all` |

These are ordinary task infrastructure subscriptions. Internal actors bypass business execution so persistence cannot prematurely complete the eventual target. The periodic wake uses the configured interval and only publishes a wake when eligible delayed work exists. No actor activates an application workflow.

`generate_task_id(function_id:, status: 'task.queued', **values)` is the task-manager subscription's persistence helper, outside the runner catalog. It maps `delay:` to seconds and accepts arguments and payload as Ruby values or serialized JSON. A root request with `source: 'scheduler'` receives the same `scheduler_owned_root` refusal. Relationship children may inherit that source.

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

Transport owns ordinary publication policy under `transport.task_publication`. Bound first sends explicitly request publisher confirmation, mandatory routing, a return result and no spool. Debug logs expose task IDs, selected stages and counts; routine actions use info and rejected or held work uses warn. Arguments, results and execution tokens are not logged.

## Standalone client

```ruby
require 'legion/extensions/tasker/client'
client = Legion::Extensions::Tasker::Client.new
trigger = client.find_trigger(runner_class: 'Example::Source', function: 'produce')
relationships = client.find_subtasks(trigger_id: trigger.fetch(:function_id)) if trigger
```

`Client.new(data_model:)` accepts a model namespace. `models_class` returns that namespace or the standard Data namespace. `find_delayed` returns an Array with target metadata. Existing `tasker_find_*` aliases remain available; `tasker_find_delayed` yields raw task hashes lazily.

## Development

The Gemfile resolves dependencies from published gems. Tests use native shared Data lifecycle with disposable storage and in-process transport. Run the full RSpec suite and RuboCop before publication.

## License

MIT

# lex-tasker

Task persistence and routing for [LegionIO](https://github.com/LegionIO/LegionIO): relationship-linked children, delayed publication, status updates, and task housekeeping. Tasker requires a connected `legion-data` database and transport. It does not execute business functions itself.

## Installation

```sh
gem install lex-tasker
```

Version 0.4.14 requires `legion-settings >= 1.4.5`, `legion-data >= 1.11.7`, and released `legion-transport >= 1.4.32`. Actor mode requires Core to propagate persistence errors. Run Data migrations before starting Tasker. The framework discovers the extension's runners, queues, and actors automatically. The standalone lookup client does not require Core.

`LEGION_MODE=lite` uses in-process transport; Tasker still requires a real database. Lite mode is useful for integration tests but does not make the in-process broker durable.

## Existing delayed work

Run Data migrations before loading Tasker. Tasker keeps migrations 001 and 002 so a database that has already run them can open at its existing version. On upgrade Tasker checks that queued historical payloads are readable without rewriting them. A malformed snapshot prevents the migration from completing. Inspect the recorded task ID before retrying.

Tasker understands the flat relationship snapshot from 0.3.10, the 0.4.0 dispatch envelope and CLI tasks with only serialized `function_args`. Relationship children keep their saved delay, inputs and templates even when their relationship changes. A direct CLI invocation uses the registered function and its stored delay. If an older producer discarded that delay, the configured default applies.

Flat historical children retain the earliest deadline recorded on the task, snapshot or parent payload. Parent execution tokens and attempt IDs do not become the child's execution ownership. Canonical saved dispatches retain their existing reader and identity.

Before rolling back, stop workers and back up the database. A rollback can restore prior conversion backups only while the task is still delayed, its converted fields are unchanged and no historical dispatch references it. If the schema cannot represent the original values or any row has advanced, the rollback fails and retains the backups.

## Persistence and publication

1. `check_subtasks` accepts the host's `result` and `original_args` alongside the existing `results` and `function_args` forms. Polls and untracked calls may omit `task_id`. A supplied ID must refer to a persisted parent.
2. Tasker selects active relationships that permit the chain. It skips disabled and local-only actions and checks the depth and fanout limits before creating children.
3. Each relationship and result has its own destination, original arguments and lineage. Ordinary relationships run conditions before transformations. A destination with neither stage receives its arguments directly. The registered runner routing key takes precedence over the legacy exchange and queue prefix.
4. Ordinary children start as delayed Task rows with a stored `{ message_type:, options: }` envelope. An immediate child uses a zero delay. Technical evaluations and workflow reviews reserve immediate children in `task.dispatching`. Each delivery must claim the pending row before calling `publish!`, so competing workers cannot publish the same pending task twice.
5. Tasker propagates attachment and publication errors. A known preparation failure or definite `unroutable`/`nacked` rejection can return a child to its previous pending status if the destination has not advanced. Confirmation timeouts, spooled messages and interrupted publications retain the queued claim for ordinary work and [technical evaluations](#independent-technical-evaluations). Parent redelivery and delayed polling do not send it again. A stale update cannot rewind a completed task.

The database and broker operate independently. A crash between the status update and broker acceptance can leave a task queued. Handlers that perform external effects still need idempotency.

The periodic wakeup and delayed fetch share a database query for eligible tasks. Future children wait without loading their payloads into Ruby. A cancellation or an expired parent can end the wait early. The worker checks the stored delay and deadlines again before delivery.

If a binding or required Synapse component is missing on a worker, the delayed
child keeps its identity and remains pending. Tasker continues dispatching
other eligible work in the batch, then raises the first delivery error.
Restoring the binding or component lets a later poll retry the same child.

Tasker checks for cancellation and unsuccessful terminal states before evaluating a relationship and again when inserting the child. A cancellation timestamp settles a pending task as `task.cancelled`. Later deliveries cannot replace a finalized task's arguments, payload or results, even if the update omits its status.

### Workers without database access

A `TaskUpdate` for `task.running` checks the supplied tenant, token and attempt against the stored task. A concurrent change to the tenant, function or execution identity prevents the write. Older messages without extra scope continue to work on unclaimed tasks.

A worker can finish a tracked task by sending `TaskUpdate` on `task.update` with a `runner_outcome` object. The object carries the registered `runner_class` and `function` strings and an optional `attempt_id`. Ordinary receipts require no privacy marker. Explicit legacy `gaia_private` booleans retain their existing behavior; malformed supplied values are rejected. The existing top-level `tenant_id` and `token` identify the tenant and execution when applicable.

Tasker checks the identity against the stored task before writing. Only the delivery that changes the row can emit an outcome. After commit the host receives `task.completed`, `task.skipped`, `task.cancelled` or `task.failed` with the actual stored status. A rolled-back change emits nothing. The event is process-local and carries no arguments or results. Ordinary status updates keep their previous behavior.

For a typed outcome, a non-null tenant stored on the task must match the supplied top-level `tenant_id` exactly. Missing, null or conflicting receipt scope returns `outcome_mismatch` without changing that task or emitting an outcome. Existing nil-tenant rows and untyped status updates keep their prior behavior; Tasker does not guess omitted scope from settings or broker topology.

An optional `outcome_code` carries a declared, lowercase identifier of at most
64 characters. Tasker forwards it only for a verified non-private receipt and
captures its value before commit. Free-form errors, arguments and result bodies
are never added to the event. Install this consumer before Core 1.9.82 workers.

The worker sends a separate `CheckSubtask` on `task.subtask.check` with `required_parent_status: 'task.completed'` and the parent `execution_token` when present. The two queues can deliver out of order. If the parent is still running, Tasker raises before evaluating relationships and lets the subscription retry. An unsuccessful terminal status or a mismatched execution ends the branch.

When a relationship task already has a saved public result, Tasker checks that the new result matches it before evaluating relationships and again before creating children. Matching Arrays retain the existing fanout contract and distinct child identities. A private check cannot replace a saved public result. A status-only parent has no stored output to compare. Matching redeliveries reuse the same child.

Upgrade Tasker consumers before workers start sending these optional fields. Polls and older checks without the prerequisite still work.

## Optional Synapse routing

Load [lex-synapse](https://github.com/LegionIO/lex-synapse) to evaluate explicitly wrapped relationships before creating their child tasks. An accepted evaluation supplies the child arguments directly and skips the ordinary condition and transformation stages. Synapse output must be a Hash.

When Synapse returns a signal ID, Tasker stores it on the child. For a delayed child, the same database transaction records the task ID, target runner and function on the signal. This allows Synapse to reconcile a cancellation, expiry or blocked destination even if the child was never published. If the attachment fails, Tasker rolls back the delayed insert.

Tasker verifies the attachment before each delivery attempt. A missing integration blocks publication of a correlated child until the integration is available. The business function receives no internal signal ID. Synapse consumes the destination's completion or failure event.

Tasker passes the original runner arguments separately from the individual result. For a tracked parent it also passes an `evaluation_key` built from the parent task, relationship and result index. This lets Synapse recognize a repeated evaluation even when the first result was rejected and has no child. Older Synapse versions ignore the key and can record the evaluation again. Tasker reuses existing children even after completion. Untracked polls have no stable parent ID and send a nil key.

For tracked, enrolled relationships, the child inherits the tenant stored on
the parent. The completion must carry the same tenant. An omitted tenant agrees
only with an unscoped parent. Tasker checks again before creating the child
and before publishing delayed work. A conflicting replay cannot wake a pending
child. Untracked polls and ordinary static relationships retain their existing
routing behavior.

### Independent technical evaluations

The optional `github.technical.eval` relationship uses type `technical_canary`.
It requires a completed source task with the same tenant and exactly one
recorded event. Tasker sends the stored event to Eval only when Synapse
admits it unchanged and supplies a signal. A missing integration, an idle
poll or an altered receipt cannot dispatch an ordinary fallback job.
If the receiving worker lacks Synapse 0.4.44 support, a valid check raises
`SynapseUnavailable` for the subscription's bounded retry policy. All
consumers must support the route before enabling it. Repeated failures can
exhaust the broker's retries and send the original check to dead lettering.

Use GitHub 0.3.11+, Eval 0.3.16+, Scheduler 0.4.3+ and Synapse 0.4.44+ for
this workflow. Enable the source and evaluator in the host configuration,
then inspect `legionio workflow github-eval --enable --dry-run` before
activating. `--history` reports poll and evaluation jobs separately.

For this route Tasker saves the immediate child and attaches its Synapse
signal in one transaction. The initial `task.dispatching` status keeps older
delayed workers from taking the child before that attachment commits.

Tasker retries the same evaluation after a confirmed pre-publication failure
or when Transport reports `:unroutable` or `:nacked`. An interrupted publisher,
a confirmation timeout, a spooled message or an uncertain transport failure
leaves the child in `task.queued`. Neither a
repeated parent notification nor scheduled recovery sends another copy.
The original worker can still report its result. If no result arrives,
check the child ID, signal and broker or spool records before intervening.
Queued status alone cannot establish that Eval ran.

The existing delayed wakeup also checks for missing technical evaluations.
It reads completed Scheduler occurrences for the configured tenant, active
schedule version and enrollment. It reuses the original task receipt and
signal without polling GitHub again. It can create a missing child or retry
the same unpublished reservation. Idle polls, queued or terminal children
and unrelated relationships are left alone.

If shutdown interrupts a recovery page, the wake returns `status: :deferred`,
`reason: :shutting_down` and the affected `parent_id`. The `requested` flag
still describes the ordinary delayed queue. The next eligible wake rechecks
the original receipt and reuses any existing signal or unpublished reservation.

Use `extensions.tasker.technical_recovery` to tune this check. It runs on
the first eligible wake and at most once per `interval_seconds` (default 60)
per actor. Each pass examines up to `batch_size` candidates (10), with a
`grace_seconds` delay (30) and a `max_age_seconds` window (86400). These
are positive integers and the window must exceed the grace period. Set
`enabled` to `false` to turn off recovery while retaining ordinary delayed work.

After a host reload Tasker checks whether Synapse is available before
evaluating or attaching a signal. Older Synapse versions use the host’s
dispatch policy when available. Unwrapped jobs keep their ordinary routing,
while a previously correlated job waits for its integration to return.
Recovery waits for both Scheduler and Synapse. Standalone clients require
no host registry.

### Opt-in GAIA workflow review

Install Tasker 0.4.7 or later and Synapse 0.4.43 or later on all workers
that process this relationship. The host and Executive must support saving
the declared `success` and `status` outputs of `Goals#advance`.
Use the host’s `legionio workflow gaia-review --status` and
`legionio workflow gaia-review --enable --dry-run` commands to inspect the
registered endpoints. An explicit `--enable` enrolls `gaia.workflow.review`.
The host’s `--disable` stops new reviews. Existing relationships are independent.

The host records the latest Executive task ID as `after_task_id` on initial
activation and reactivation. Tasker requires a newer parent at selection,
child creation and delivery. A delayed completion from a disabled interval
therefore cannot start a new review. Legacy review links with no activation
metadata remain readable. Completed reviews retain their history.

Tick already submits Executive’s local `Goals#advance` through the job engine.
This workflow needs no new scheduler or polling actor. Only an active
`synapse_review` relationship can use this path. Tasker requires a tracked,
completed parent, a matching tenant and a single successful `ready` result.
The parent must also have the exact stored receipt `{ success: true, status: 'ready' }`.
Earlier stages, missing receipts and untracked polls do not consume a review
or a fanout slot.

Synapse validates the enrolled relationship and returns a correlated signal.
Tasker sends `{ status: 'ready' }` to `GaiaReport#review_workflow` with the
task lineage. Original arguments, prompts, drafts and other result fields
stay out of the review. An unavailable or unwrapped Synapse cannot fall back
to ordinary dispatch for this type.

Tasker commits the immediate child as `task.dispatching` and attaches its
signal in the same transaction. This keeps older delayed workers from
rebuilding a message without its arguments. A crash before the claim or a
definite rejection leaves the same reservation for the owning tenant's
delayed worker. A repeated completion can claim that reservation too.
Only one worker can advance it to `task.queued`. An uncertain publication
stays queued.

Before sending, Tasker checks the parent receipt, tenant, activation,
registered destination and original signal. A stale review becomes
`task.blocked`. Remote completion updates must include the host's matching
`runner_outcome` receipt. A bare completion cannot establish that a review
ran. A completed report may legitimately contain no measurements. Upgrade
all writers because older hosts that write directly to Data bypass Tasker.

### Recovering a missing review

A worker without Synapse can acknowledge the parent while other relationships
continue. Starting in 0.4.6, the existing delayed wake checks for missing
reviews using `extensions.tasker.technical_recovery`. The review and GitHub
scans have separate cursors and share the same limits. Each scan examines
up to ten candidates every 60 seconds by default.

**Enabling this version can recover earlier eligible work.** Recovery needs
Synapse 0.4.44 or later to verify the activation boundary. The default
window covers the last 24 hours with a 30-second grace period. Recovery
requires a current enrollment, an explicit activation boundary, the same
tenant and a completed root task with the exact stored ready receipt. A
prior child or an already claimed signal prevents a second handoff. The
review scan never reruns the Executive or any sibling relationship.

The wake reports `review_recovery` counts for examined, created and skipped
parents when a page has candidates. Check `action=review_recovery` in the
logs. Creation alone earns no credit. Use
`legionio workflow gaia-review --history` to inspect completed reports
and whether they found evidence.

## Runner and actor reference

All public runner methods use keyword arguments and return a Hash. Internal helpers may return other values.

`purge_old` preserves tasks referenced by Scheduler logs or occurrences, even when the Scheduler gem is absent on this worker. These references do not count against the purge limit.

| Runner | Methods | Operation |
|---|---|---|
| `CheckSubtask` | `check_subtasks(runner_class:, function:, task_id: nil, **context)` | Create and publish relationship children; return counts and task IDs |
| `FetchDelayed` | `fetch(now: Time.now)`, `push` | Publish due tasks or a poll wakeup; return dispatched/cancelled/expired counts |
| `Updater` | `update_status(task_id:, **values)` | Update one row's status, JSON fields, or cancellation; return success/changed/task_id and updated values |
| `TaskManager` | `expire_queued(age_seconds: nil, limit: nil)`, `purge_old(age_seconds: nil, limit: nil, status: nil)` | Expire stale queued work or purge aged terminal tasks |
| `Log` | `add_log`, `delete_log`, `delete_task_logs`, `delete_node_logs`, `delete_all` | Task log persistence and deletion |

`FetchDelayedPush` sends a confirmed wakeup when delayed work is due. `FetchDelayed` consumes it. Internal actors bypass the generic business runner so persistence and orchestration cannot prematurely complete the eventual target task. Configure housekeeping cadence through your deployment's scheduler.

The task-manager subscription calls `generate_task_id(function_id:, status: 'task.queued', **values)` as a persistence helper. It creates one task and returns its fields with `success` and `task_id`. Only the housekeeping operations appear in the TaskManager runner catalog.

`purge_old(age:)` accepts days and `expire_queued(age:)` accepts hours. `age_seconds:` takes precedence when present. A wildcard purge still excludes active work. `generate_task_id` maps `delay:` to `task_delay` in seconds. It accepts `args` and `payload` and stores them in `function_args` and `payload`, preserving already serialized strings. `update_status` accepts `status`, `function_args`, `payload`, `results`, and `cancelled_at`. JSON fields may be Ruby values or already serialized strings. An update of a missing task returns `success: false`; an update with no supported fields returns `changed: false`. Updater writes are ordinary model operations, not execution-ownership transitions. Queued expiry changes only rows whose selected status and cancellation state are still current.

## Settings

Tasker reads dynamic process-local policy from `Legion::Settings[:extensions][:tasker]` through the native settings helper included by TaskFinder. Standalone runners use the same defaults without host injection. `def self.default_settings` lives in root `tasker.rb`, where defaults are registered at boot—not during client construction or reads. Statuses, routes, message types, and metadata use `Legion::Transport::Task::Protocol`; settings cannot rename persisted or wire identities.

| Extension setting | Default |
|---|---:|
| `delayed_poll_interval_seconds` | `1` |
| `delayed_batch_size` (eligible work per poll) | `100` |
| `default_delay_seconds` | `0` |
| `empty_templates` | `["", "{}", "[]", "null"]` |
| `execution.max_depth` | `100` |
| `execution.max_fanout` | `1000` |
| `housekeeping.purge_age_seconds` | `2678400` (31 days) |
| `housekeeping.purge_limit` | `100` |
| `housekeeping.queued_age_seconds` | `3600` |
| `housekeeping.recovery_limit` | `10` |
| `housekeeping.queued_statuses` | `queued`, `conditioner_queued`, `transformer_queued` |

Tasker's queue names and routes are fixed. Only wakeup expiration (`transport.fetch_delayed_expiration_ms`) and queue TTL (`transport.fetch_delayed_ttl_ms`) remain configurable transport policy. Transport owns publication policy under `transport.task_publication`; Tasker uses `publish!` without overriding those settings.

## Standalone lookup client

```ruby
require 'legion/extensions/tasker/client'

client = Legion::Extensions::Tasker::Client.new
trigger = client.find_trigger(runner_class: 'Example::Source', function: 'produce')
relationships = client.find_subtasks(trigger_id: trigger.fetch(:function_id)) if trigger
client.find_delayed.each { |task| puts task.fetch(:id) }
```

`Client.new(data_model:)` accepts a model namespace and `models_class` returns it or the standard Legion Data namespace. `find_delayed` returns an Array with target routing metadata. The `tasker_find_*` names remain available and `tasker_find_delayed` yields raw task hashes lazily.

## Development

When local companions are present, the Gemfile resolves them from `.ci-dependencies/<repo>` or the monorepo root two directories above the extension. CI uses the released dependencies. Tests use SQLite and in-process transport. The full suite writes local coverage reports under `coverage/` using SimpleCov 1.3.3 or later.

## License

MIT

# Changelog

## [0.4.25] - 2027-01-01

### Fixed
- Retain Host's verified process or authenticated owner on bound local roots and local children. Compare the saved owner on replay and before child execution. Keep local owner fields out of fleet messages.

## [0.4.24] - 2027-01-01

### Added
- Admit an owner-bound local root through Host, persist it once against the saved graph revision and schedule the same task on the local pool. Recheck its registration, binding and arguments before execution. Each saved relationship continues to select its own local or fleet delivery.

## [0.4.23] - 2027-01-01

### Added
- Dispatch bound relationship children on the Host local pool when the installed relationship explicitly selects local execution. Preserve the original graph, child identity and saved destination arguments across delay and replay. Keep fleet delivery on the existing broker path.

## [0.4.22] - 2027-01-01

### Fixed
- Allow a committed local-only source on a bound chain to trigger eligible fleet children, including delayed work. Remote submission and pickup still require a remotely invocable destination.

## [0.4.21] - 2027-01-01

### Fixed
- Hold delayed delivery and receiver pickup when a named relationship has only a chain ID and no saved entry binding. Preserve the original task for reconciliation and keep standalone relationships available.

## [0.4.20] - 2027-01-01

### Fixed
- Require the original root binding for named chains and recheck the full installed graph before delayed publication. Keep standalone relationship checks independent of optional extensions.
- Validate saved routes, rules, lineage and arguments. Hold unsupported historical dispatch controls under their original identity without sending or rewriting them.
- Reject conflicting function and attempt identities on status receipts. Keep the committed result when an optional observer fails.

### Compatibility
- Retain Data 1.11.29 and Transport 1.4.35 as minimums. Owners must reconcile affected definitions, pending publications and destination receipts before switching those workflows. No conversion or replay runs on upgrade.

## [0.4.19] - 2027-01-01

### Changed
- Leave occurrence creation and publication with Scheduler. Tasker follows the registered source runner's completion through `CheckSubtask` and persisted relationships. It needs no Scheduler gem, models or migrations.
- Require published Data 1.11.29 for guarded bound writes and byte-safe Task updates on SQLite and PostgreSQL. Resolve published gems in development and CI, including the isolated PostgreSQL suite.
- Use the host's standard runner lookup for the delayed subscription. The separate wakeup timer still targets `FetchDelayed.push`.

### Fixed
- Return `scheduler_owned_root` on a direct attempt to submit a Scheduler root. Leave the original Task, keys and publication evidence unchanged and send nothing.
- Carry schedule, occurrence and definition metadata through native child dispatch and retained receipts without consulting a schedule during publication or receiver pickup.

## [0.4.18] - 2027-01-01

### Added
- Admit and publish a native bound root once through corrected Data guarded writes, preserving exact original receipts and unknown outcomes without duplicate sends.
- Create bound children through the native complete-graph/parent predicate and unique submission identity, retaining original edge definitions, target commitments, child indexes and native delayed/stage routes.
- The 0.4.18 candidate included adoption of an existing queued Scheduler occurrence. Version 0.4.19 removes that path.
- Use Data's independent byte-safe Task CAS for receiver claims, completion and actual publication evidence; later graph changes cannot veto completed effects.

### Fixed
- Keep local acceptance and confirmation timeouts unknown, preserve native exceptions, and retain correlated definite rejection evidence separately.
- Preserve complete native payload metadata through ordinary updates. Test guarded writes and byte-safe claim and terminal updates against the Data 1.11.29 source in SQLite and isolated PostgreSQL CI.

## [0.4.17] - 2027-01-01

### Added
- Read complete persisted named graph commitments and original retained submissions across every task status, without publication or current-definition substitution.
- Project an exact declared next action from retained native task/graph evidence through an in-process helper, holding ambiguity without choosing a branch or creating work.
- Issue one native receiver attempt through a conditional SQLite Task write, retaining the original claim without execution permission on replay.
- Retain each newly created child's actual result index beside its canonical dispatch so native readers can corroborate the original existing idempotency key.

### Fixed
- Preserve complete entry bindings, publication evidence and execution claims during task persistence and payload updates; require the saved attempt, token, target, input and tenant for claimed completion.
- Check active bound chains, committed root results and graph changes before first child selection. Unsupported bound creation remains held while ordinary unbound relationships retain their behavior.
- Qualify released Data 1.11.26 and Transport 1.4.35 without stale source pins or automatic sibling overrides. New root submission, guarded bound creation and producer activation are not included in this slice.

## [0.4.16] - 2026-12-31

### Fixed
- Validate the shared Task model binding before migration verification through the native Data API, preserving the original source check without passing a database connection.
- Qualify interrupted rollback retry through the real migration entry against corrected Data, retaining saved task values and the existing extension journal.
- Keep ordinary fleet reads and accepted historical numeric-string delays explicit; select the corrected immutable Data input for both test and security CI.

## [0.4.15] - 2026-12-31

### Changed
- Route ordinary saved chains through their registered destination and optional condition, transformation and delay stages. Remove direct application-extension invocation, business-result admission, specialized recovery and receipt policy from task orchestration.
- Report unsupported relationship types and conflicting registered destinations before publication, retaining historical payloads, identities and uncertain send claims unchanged. This release does not convert or replay existing work.
- Use named Data model lookups and the existing shared backup model lifecycle. Preserve both shipped numbered migrations and their schema receipts.
- Report typed outcomes only after a successful native conditional write with matching stored identity and status, without application transactions, database locks or commit callbacks.

### Fixed
- Persist the outgoing tenant on newly created ordinary children and preserve the complete original result receipt, lineage, saved rules and earliest deadline.
- Distinguish complete canonical envelopes from historical flat snapshots with inert options, preserving the original delay and cancellation semantics.
- Keep implementation helpers outside runner catalogs, accept extra keyword context, restore the runner-return lint rule and add structured task lifecycle logging.
- Make the container release script fail on command errors and build images for the declared extension version.

## [0.4.14] - 2026-12-31

### Fixed
- Require typed outcomes for a task with a persisted tenant to carry that exact tenant. Missing, null or conflicting scope cannot complete that task; existing nil-tenant rows and untyped status updates retain their compatibility behavior.

## [0.4.13] - 2026-12-31

### Fixed
- Retain ordinary task publication claims after confirmation timeouts, spooling or interruption. Retry the original child only after a definite rejection or known preparation failure.
- Accept matching stored Array results for tracked relationship fanout without creating duplicate children on redelivery.
- Preserve the earliest historical deadline and exclude inherited parent execution tokens and attempts when reading flat delayed payloads.
- Accept ordinary runner receipts without a legacy privacy marker while preserving explicit legacy receipt behavior and committed outcome reporting.

## [0.4.12] - 2026-12-31

### Added
- Preserve bounded public outcome codes from verified runner receipts through committed task completion, without forwarding private diagnostics or result bodies.
- Detach diagnostic values from caller-owned deliveries and retain existing ownership, rollback, supersession and redelivery guarantees.

### Fixed
- Include the native Settings helper on TaskFinder so standalone runner calls load Tasker defaults without host or test injection.

## [0.4.11] - 2026-12-27

### Fixed
- Replace the unused Codecov uploader dependency, which caps SimpleCov below its patched releases, with SimpleCov 1.3.3 or later. Generate local coverage when the full suite runs.

## [0.4.10] - 2026-12-26

### Fixed
- Preserve relationship delays for recovery-created workflow review children.
- Require legion-data 1.11.7 for Task status APIs.

## [0.4.9] - 2026-12-24

### Fixed
- Keep a GitHub evaluation queued if the worker is interrupted while awaiting publication confirmation. Recovery and parent redelivery preserve the original task and signal without sending a second packet. A verified pre-publication failure or definite broker rejection still permits retry.

## [0.4.8] - 2026-12-24

### Fixed
- Keep `generate_task_id` available to the TaskManager subscription and Ruby callers without registering it as a new runner function, HTTP route or tool. Preserve stored JSON and delay handling.

## [0.4.7] - 2026-12-24

### Fixed
- Reserve immediate GAIA reviews and attach the signal before publishing. Older delayed workers can no longer send the same task without its ready status or parent.
- Let the owning worker resume a confirmed unsent review after checking the original receipt, activation, destination and signal. Keep uncertain publications queued and preserve unrelated delayed jobs.
- Require a matching runner outcome before a remote completion can finalize a workflow review. A bare completion from an older worker cannot turn a skipped review into a success.

## [0.4.6] - 2026-12-24

### Fixed
- Recover missing GAIA reviews from eligible, committed Executive receipts on the existing delayed wake. Recheck enrollment, activation, tenant and destination before creating one status-only child and attaching its signal. Preserve unrelated relationships and any existing delivery.
- Keep a review queued after an uncertain publication. A definite rejection can retry through the delayed worker, which revalidates the recovered review against the current route and original signal.

## [0.4.5] - 2026-12-24

### Fixed
- Report the affected parent when shutdown interrupts technical recovery. Retain the original receipt and any existing signal so the next eligible wake can finish the handoff once. Synapse failures during normal operation and publication errors still propagate.

## [0.4.4] - 2026-12-24

### Fixed
- Keep a technical evaluation queued when Transport cannot confirm delivery or has spooled the message. Repeated parent notifications and scheduled recovery reuse the existing child without sending it again. A definite routing rejection or negative acknowledgement still permits a retry with the same signal.

## [0.4.3] - 2026-12-24

### Fixed
- Respect active Synapse and Scheduler bindings after a role change. Earlier loaded constants cannot redirect current jobs into retired stores. Keep correlated deliveries pending while independent work proceeds.
- Check supplied tenant, execution token and attempt on `task.running` updates. Guard the write against concurrent changes to execution identity.
- Return an eligible collector receipt to the subscription's bounded retry path when the worker lacks Synapse technical evaluation support. A replay uses the original event and task.
- Reserve each immediate technical evaluation and attach its signal atomically before publishing. This keeps older delayed workers from taking an uncorrelated task.
- Recover missing or unpublished evaluations from completed Scheduler occurrences on the existing delayed wakeup. Bound recovery by tenant, activation, schedule version, age and batch size. Keep queued and completed deliveries intact.

### Added
- Admit a `technical_canary` child only for a completed, scoped collector task with a matching stored event and an enrolled Synapse signal. Recheck the relationship before delivery and retain the original evidence.

## [0.4.2] - 2026-12-23

### Added
- Reuse a single child for an explicitly enrolled `synapse_review` relationship when the tracked parent's stored receipt confirms a successful ready result. Recheck the receipt, tenant and active relationship before retrying delivery.
- Send only the ready status as review input. Keep prompts, source arguments and unrelated result fields out of review messages and stored child payloads. Existing relationship types retain their input and routing contracts.

### Fixed
- Keep unrelated delayed deliveries moving when a worker lacks the optional Synapse integration or review activation check. Preserve the pending child and re-raise the original failure after the batch.
- Check the review relationship’s activation boundary before evaluation, insertion and delayed delivery. A later enable cannot admit work that started while the link was disabled.
- Persist the parent tenant on tracked Synapse children so confirmed deliveries appear in the correct workflow history. Reject conflicting completion scopes and block retries after a stored scope changes.

## [0.4.1] - 2026-12-23

### Added
- Honor `required_parent_status: 'task.completed'` on tracked checks. Ask the subscription to retry early checks. Compare stored public relationship results before evaluation and child creation. Preserve unmarked deliveries and polls.
- Validate optional `runner_outcome` metadata against the task's registered function and runner. Report the persisted status to the host only after a successful commit. Ignore duplicates and stale execution tokens.
- Evaluate opted-in Synapse relationships before creating children. Keep accepted signal IDs with delayed work, attach each signal to the target task before publication and leave downstream outcome recording to Synapse (LegionIO/lex-synapse#18).
- Pass the original runner arguments and a stable evaluation key for each tracked relationship result so Synapse can identify repeats before a child exists.

### Fixed
- Restore the published client lookup names, injected model namespace, direct transport require paths and housekeeping `age:` units. Keep `age_seconds:` for callers using seconds.
- Load the five task subscriptions on the standard actor DSL. Accept untracked poll results, symbol function names and the runner's original arguments. Respect registered routing keys and keep disabled and local-only actions off the broker.
- Reuse stored children on redelivery, guard concurrent publication and retry failed handoffs with the same task ID and signal. Preserve terminal results when stale status updates arrive.
- Check for due work before sending confirmed delayed wakeups. Honor stored deadlines, CLI argument-only tasks and historical relationship snapshots.
- Select due children and cancelled or expired parents in a single query so a backlog of future work no longer causes a lookup for every parent.
- Attach a delayed Synapse signal when creating its child so a cancellation, expiry or blocked destination can be reconciled before first delivery. Verify the same attachment again before publishing.
- Ignore late completions for skipped, cancelled and other unsuccessful terminal parents. Check the parent before evaluation and again at child creation. Keep cancellation markers and finalized task values intact on late updates.
- Preserve tasks referenced by schedule logs or occurrences. Apply the purge limit after removing these tasks from consideration.
- Keep migration numbers 001 and 002. Verify delayed envelopes without rewriting stored tasks and preserve guarded rollback for previously converted records.

### Changed
- Use the published Data task model and Transport task protocol. Remove the dependency on unreleased execution leases, dispatch tables and companion CI pins.

## [0.4.0] - 2026-10-30

### Added
- Durable outbox relay with explicit message-type mapping, confirmed publication, lease recovery, and terminal cancellation/expiry discard.
- Atomic, idempotent relationship children with bounded depth/fanout and inherited identity, input, schema, deadlines, and chain lineage.
- Real Sequel model and in-process transport regression coverage for child creation, delayed replay, publication failure, and guarded lifecycle changes.
- Versioned delayed-backlog conversion from stored historical snapshots, with deterministic dispatch keys, transactional diagnostics, and an exact-value rollback journal.

### Changed
- Immediate and delayed tasks share one stored dispatch envelope; delayed polling no longer reconstructs or loses the original input and policy.
- Status updates, queue expiry, and abandoned execution recovery use guarded persistence transitions; old queued events cannot overwrite terminal results.
- Keep depth/fanout and outbox polling policy in Tasker-local settings; use immutable Transport task-protocol identities and Data dispatch statuses across nodes.
- Use Transport-owned `publish!` defaults; Data migration 144 stores durable execution policy independently of local settings.
- Require legion-settings 1.4.5, legion-data 1.11.0, and legion-transport 1.4.32; remove unused cache/crypt direct dependencies.
- Standalone client uses real database models and settings rather than an unused model injection or fake logging/settings implementations.
- Use framework-injected settings for runners and actors; standalone clients register boot defaults through Legion Settings and share the live Tasker settings namespace.

### Fixed
- Normalize joined Sequel rows at boundaries, meaningful short templates and explicit engines, delayed cancellation, and task-log deletion.
- Create task logs through the real Data model so migration 142 UUID/timestamp defaults are honored; regression specs use the actual migrated schema.
- Preserve pending outbox continuations during terminal-task purging and avoid treating unknown external effects as retryable execution.
- Give standalone delayed-migration helpers the standard live settings helper; isolate spec defaults in canonical settings so configured empty recovery lists remain authoritative.

## [0.3.10] - 2026-04-13

### Added
- Select `engine` column from `relationships` in `TaskFinder#subtask_query` — propagates engine selection through `build_task_hash` to SubTask dispatch

## [0.3.9] - 2026-03-31

### Fixed
- Version bump from previous branch (fleet/ws-00h runner fixes)

## [0.3.8] - 2026-03-31

### Fixed
- type guard cache returns in `find_trigger` (must be Hash) and `find_subtasks` (must be Array) — cache deserialization can return String instead of Hash, causing `TypeError: no implicit conversion of Symbol into Integer`
- `check_subtasks` guard changed from `unless trigger` to `unless trigger.is_a?(Hash)` for same reason

## [0.3.7] - 2026-03-30

### Fixed
- guard against `no implicit conversion of Symbol into Integer` in `send_task` — check `opts[:result].is_a?(Hash)` before accessing `[:success]` in both CheckSubtask and FetchDelayed runners

## [0.3.6] - 2026-03-30

### Fixed
- fix recursive cache_get/cache_set regression — restore Legion::Cache.get/set calls with rubocop:disable comments to prevent future auto-correction (#3)

## [0.3.5] - 2026-03-30

### Changed
- update to rubocop-legion 0.1.7, resolve all offenses

## [0.3.4] - 2026-03-29

### Removed
- Orphaned `Transport::Queues::LexRegister` queue class — queue ownership moved to lex-lex where the Register runner and consumer live

## [0.3.3] - 2026-03-28

### Fixed
- guard `find_trigger`, `find_subtasks`, `find_delayed`, and `insert_task` against undefined `Legion::Data::Model` constants — prevents `NameError` crash when legion-data connects but models fail to load (e.g., PG migration privilege errors)

## [0.3.2] - 2026-03-24

### Fixed
- add self-contained `cache_get`/`cache_set` methods to TaskFinder with graceful fallback when legion-cache is unavailable — fixes `undefined method 'cache_get'` crash in CheckSubtask runner

## [0.3.1] - 2026-03-22

### Changed
- Add legion-cache, legion-crypt, legion-data, legion-json, legion-logging, legion-settings, legion-transport as runtime dependencies
- Replace direct Legion::Cache.get/set calls with cache_get/cache_set helper methods in Helpers::TaskFinder
- Replace direct Legion::JSON.dump call with json_dump helper in Runners::CheckSubtask
- Update spec_helper with real sub-gem helper stubs and actor base class includes
- Update specs to stub cache_get/cache_set on instance instead of Legion::Cache class methods
- Update transport queue specs to use allocate instead of new to bypass real Transport::Queue initialize

## [0.3.0] - 2026-03-18

### Added
- Standalone `Tasker::Client` for programmatic subtask dispatch
- `expire_queued` implementation (was no-op stub)
- Shared `Helpers::TaskFinder` module (deduplicated from find_subtask + fetch_delayed)

### Fixed
- `extend` -> `include` for helper modules (instance methods were unreachable via AMQP dispatch)
- SQL injection risk: raw string interpolation replaced with Sequel DSL parameterized queries
- Cross-DB: backtick quoting, `legion.` prefix, `CONCAT()` replaced with Sequel joins
- `runners/log.rb`: `payload[:node_id]` -> `opts[:node_id]` (NameError fix)
- `runners/log.rb`: `Node.where(opts[:name])` -> `Node.where(name: opts[:name])`
- `runners/log.rb`: `runner.values.nil?` -> `runner.nil?` (NoMethodError fix)
- `runners/log.rb`: `TaskLog.all.delete` -> `TaskLog.dataset.delete` (was no-op)
- `runners/updater.rb`: added missing `return` on early exit
- `runners/task_manager.rb`: Sequel chain reassignment for status filter
- `runners/task_manager.rb`: MySQL `DATE_SUB` -> `Sequel.lit` with Ruby Time
- `runners/check_subtask.rb`: nil delay guard (`.to_i.zero?`)
- `runners/check_subtask.rb`: cache mutation via `relationship.dup`
- `runners/check_subtask.rb`: nil guard after `find_trigger`
- `runners/check_subtask.rb`: result/results fan-out handles both keys
- `fetch_delayed` queue TTL from 1ms to 1000ms
- Entry point `data_required?` is now class method only
- `Helpers::TaskFinder#subtask_query` extracted to reduce AbcSize in `find_subtasks`

### Removed
- `helpers/base.rb` (empty stub)
- `helpers/fetch_delayed.rb` (merged into TaskFinder)
- `helpers/find_subtask.rb` (merged into TaskFinder)
- Debug artifact `log.unknown task.class` in updater

## [0.2.3] - 2026-03-17

### Fixed
- Qualify `status` column as `tasks.status` in SQL JOIN query to resolve ambiguous column reference in `fetch_delayed` helper

## [0.2.2] - 2026-03-13

### Added
- Initial release

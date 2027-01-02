# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/runners/fetch_delayed'
require 'legion/extensions/tasker/data/delayed_dispatch_migration'

RSpec.describe Legion::Extensions::Tasker::Data::DelayedDispatchMigration do
  let(:migration_path) { File.expand_path('../../../../../lib/legion/extensions/tasker/data/migrations', __dir__) }

  let(:runner) { Legion::Extensions::Tasker::Runners::FetchDelayed }

  before do
    migrate(target: 1)
    Legion::Data::Model::Task.restore_delayed_dispatch_backups!
  end

  def legacy_delayed_task(fixture:, **overrides)
    parent_id = fixture[:parent][:id]
    snapshot = {
      function: 'consume',
      runner_class: 'Example::Target', runner_routing_key: 'example.target.consume',
      delay: 30, conditions: '{"all":[]}', transformation: '{}', engine: 'erb',
      parent_id: parent_id, master_id: parent_id, routing_key: 'task.subtask.conditioner',
      results: { value: 42 }, payload: completion_options(fixture: fixture, deadline_at: Time.now + 600)
    }.merge(overrides)
    Legion::Data::Model::Task.create(relationship_id: fixture[:relationship].id, function_id: fixture[:action].id,
                                     parent_id: parent_id, master_id: parent_id, status: 'task.delayed', payload: Legion::JSON.dump(snapshot))
  end

  def migrate(target: 2, **)
    Legion::Data::Migration.migrate_extension(path: migration_path, namespace: 'Legion::Extensions::Tasker', name: 'tasker', target: target)
  end

  def backups
    Legion::Data::Model::TaskerDelayedDispatchBackup
  end

  it 'opens an empty schema and supports repeated upgrades and rollback' do
    expect(migrate).to eq(2)
    expect(migrate).to eq(2)
    expect(backups.count).to eq(0)
    expect(migrate(target: 0)).to eq(0)
    expect { backups.count }.to raise_error(Sequel::DatabaseError)
  end

  it 'verifies the old flat child without rewriting it, then uses its own delay, original args and template' do
    fixture = seed_relationship
    task = legacy_delayed_task(fixture: fixture, options: { status: 'task.cancelled', deadline_at: (Time.now - 60).iso8601 })
    payload = task[:payload]
    fixture[:relationship].update(delay: 900, conditions: nil, transformation: '{"changed":true}', engine: 'liquid')
    expect(migrate).to eq(2)
    expect(task.refresh[:payload]).to eq(payload)
    expect(backups.count).to eq(0)
    expect(runner.push(now: task[:created] + 29)).to include(requested: false)
    expect(runner.fetch(now: task[:created] + 29)).to include(dispatched: 0)
    receiver = bind_task_receiver(exchange: 'task')
    expect(runner.fetch(now: task[:created] + 30)).to include(dispatched: 1)
    expect(Timeout.timeout(5) { receiver.pop }).to include(task_id: task.id, function_id: fixture[:action].id,
                                                           args: { value: 42 }, function_args: { original: 'input' },
                                                           conditions: '{"all":[]}', transformation: '{}', engine: 'erb', tenant_id: 'tenant')
    expect(task.refresh[:status]).to eq('conditioner.queued')
  end

  it 'retains the earliest historical deadline without inheriting parent execution ownership' do
    fixture = seed_relationship
    deadline = Time.at(Time.now.to_i + 120)
    snapshot = {
      deadline_at: (deadline + 60).iso8601(6), execution_token: 'old-parent', attempt_id: 'old-attempt',
      payload: completion_options(fixture: fixture, deadline_at: deadline.iso8601(6), execution_token: 'parent', attempt_id: 'attempt')
    }
    task = legacy_delayed_task(fixture: fixture, **snapshot)
    receiver = bind_task_receiver(exchange: 'task')
    expect(runner.fetch(now: task[:created] + 30)).to include(dispatched: 1)
    packet = receiver.pop(timeout: 1)
    expect(Time.parse(packet[:deadline_at])).to be_within(0.001).of(deadline)
    expect(packet.keys & %i[execution_token attempt_id]).to be_empty
  end

  it 'names an invalid historical target without mutating either row' do
    fixture = seed_relationship
    valid = legacy_delayed_task(fixture: fixture)
    invalid = legacy_delayed_task(fixture: fixture, runner_class: nil)
    originals = [valid[:payload], invalid[:payload]]
    expect { migrate }.to raise_error(/task #{invalid.id}.*runner_class/)
    expect([valid.refresh[:payload], invalid.refresh[:payload]]).to eq(originals)
    expect(backups.count).to eq(0)
  end

  it 'opens intact unsupported historical work and holds only its affected dispatch' do
    fixture = seed_relationship(relationship_type: 'unsupported-example')
    task = legacy_delayed_task(fixture: fixture, relationship_type: 'unsupported-example', options: { retained: true })
    original = task.values.dup
    expect(migrate).to eq(2)
    expect(task.refresh.values).to eq(original)
    expect(runner.fetch(now: task[:created] + 30)).to include(success: false, status: 'task.blocked',
                                                              reason: :unsupported_relationship_type, task_id: task.id)
    expect(task.refresh.values).to eq(original)
    expect(backups.count).to eq(0)
  end

  it 'retains a flat named child without treating its chain ID as a graph commitment' do
    fixture = seed_bound_graph
    task = legacy_delayed_task(fixture: fixture, chain_id: fixture[:chain].id)
    receiver = bind_task_receiver(exchange: 'task')
    original = task.values.dup
    expect(migrate).to eq(2)
    expect(runner.fetch(now: task[:created] + 30)).to include(dispatched: 0, reason: :chain_binding_mismatch, task_id: task.id)
    expect(task.refresh.values).to eq(original)
    expect(receiver).to be_empty
  end

  it 'holds old flat recovery and correlation fields without rewriting the snapshot' do
    fixture = seed_relationship
    task = legacy_delayed_task(fixture: fixture, payload: completion_options(fixture: fixture, synapse_signal_id: 17),
                               review_recovery: { attempt: 3 })
    original = task.values.dup
    expect(migrate).to eq(2)
    expect(runner.fetch(now: task[:created] + 30)).to include(dispatched: 0, reason: :unsupported_relationship_type, task_id: task.id)
    expect(task.refresh.values).to eq(original)
  end

  it 'still rejects a forged historical target when its type is unsupported' do
    fixture = seed_relationship(relationship_type: 'unsupported-example')
    task = legacy_delayed_task(fixture: fixture, relationship_type: 'unsupported-example', function_id: -1)
    original = task.values.dup
    expect { migrate }.to raise_error(ArgumentError, /conflicting target IDs/)
    expect(task.refresh.values).to eq(original)
    expect(backups.count).to eq(0)
  end

  it 'rejects verification before reading a Task model still bound to the previous shared target' do
    legacy_delayed_task(fixture: seed_relationship)
    Legion::Data::Connection.shutdown
    Legion::Data::Connection.setup
    expect { described_class.upgrade }.to raise_error(Sequel::Error, /bound|binding|load/)
  ensure
    Legion::Data::Connection.shutdown
    Legion::Data.setup_global
  end

  def previously_migrated_child(fixture:, **)
    task = legacy_delayed_task(fixture: fixture)
    original = task.values.slice(:payload, :task_delay, :depth)
    envelope = { event_key: "task:#{task.id}:legacy-dispatch", message_type: 'dynamic',
                 options: { task_id: task.id, function_id: task[:function_id], function: 'consume',
                            runner_class: 'Example::Target', tenant_id: 'tenant',
                            routing_key: 'example.target.consume', args: { value: 42 } } }
    converted = { payload: Legion::JSON.dump(envelope), task_delay: 30, depth: 1 }
    task.update(converted)
    backups.dataset.insert(task_id: task.id, original_values: Legion::JSON.dump(original), canonical_values: Legion::JSON.dump(converted))
    [task, original]
  end

  it 'can roll back a previously converted delayed row while still unchanged' do
    migrate
    task, original = previously_migrated_child(fixture: seed_relationship)
    migrate(target: 1)
    expect(task.refresh.values).to include(original)
    expect(backups.count).to eq(0)
  end

  it 'retries the real migration after original values were restored but the journal receipt remained' do
    migrate
    task, original = previously_migrated_child(fixture: seed_relationship)
    receipt = backups[task.id].values.dup
    Legion::Data::Model::Task.where(id: task.id).update(original)
    restored = task.refresh.values.dup
    journal = Legion::Data::Model::Extension.first(namespace: 'Legion::Extensions::Tasker')
    expect(journal[:schema_version]).to eq(2)
    expect(backups[task.id].values).to eq(receipt)

    expect(migrate(target: 1)).to eq(1)
    expect(task.refresh.values).to eq(restored)
    expect(backups.count).to eq(0)
    expect(journal.refresh[:schema_version]).to eq(1)
    expect(migrate(target: 1)).to eq(1)
    expect(migrate).to eq(2)
    expect(task.refresh.values).to eq(restored)
    expect(backups.count).to eq(0)
    expect(journal.refresh[:schema_version]).to eq(2)
  end

  it 'preserves prior backups when opening a migrated schema and refuses rollback after delivery' do
    migrate
    task, = previously_migrated_child(fixture: seed_relationship)
    expect(migrate).to eq(2)
    receiver = bind_task_receiver(exchange: 'example')
    expect(runner.fetch(now: task[:created] + 30)).to include(dispatched: 1)
    expect(Timeout.timeout(5) { receiver.pop }).to include(task_id: task.id, args: { value: 42 })
    expect { migrate(target: 0) }.to raise_error(/task #{task.id}/)
    expect(backups.count).to eq(1)
    expect(task.refresh[:status]).to eq('task.queued')
  end

  it 'preserves recovery information if a historical schema cannot represent the backup' do
    migrate
    task, original = previously_migrated_child(fixture: seed_relationship)
    backup = backups[task.id]
    backup.update(original_values: Legion::JSON.dump(original.merge(deadline_at: Time.now)))
    expect { migrate(target: 0) }.to raise_error(/task #{task.id}.*deadline_at/)
    expect(backups.count).to eq(1)
    expect(task.refresh[:depth]).to eq(1)
  end

  it 'protects backups referenced by a historical pending dispatch' do
    migrate
    task, = previously_migrated_child(fixture: seed_relationship)
    migrate_tasker_fixture(name: 'dispatch_references')
    expect { migrate(target: 0) }.to raise_error(/dispatched task #{task.id}/)
    expect(backups.count).to eq(1)
    expect(task.refresh[:depth]).to eq(1)
  end
end

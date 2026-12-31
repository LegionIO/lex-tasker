# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/runners/updater'
require 'legion/transport/messages/task_update'

RSpec.describe Legion::Extensions::Tasker::Runners::Updater do
  subject(:runner) { described_class }

  it 'acknowledges stale updates without replacing a completed task or its result' do
    task = Legion::Data::Model::Task.create(status: 'task.completed', results: '{"answer":42}')
    expect(runner.update_status(task_id: task.id, status: 'task.queued', results: { answer: 'late' })).to include(success: true, changed: false)
    expect(task.refresh[:status]).to eq('task.completed')
    expect(Legion::JSON.load(task[:results])).to eq(answer: 42)
  end

  it 'keeps an exception and its absent result on replay of a plain completion' do
    task = Legion::Data::Model::Task.create(status: 'task.exception')
    update = Legion::Transport::Messages::TaskUpdate.new(task_id: task.id, status: 'task.completed')
    delivery = Legion::JSON.load(update.encode_message).merge(update.headers.transform_keys(&:to_sym))
    expect(runner.update_status(**delivery)).to include(success: true, changed: false)
    expect(task.refresh.values).to include(status: 'task.exception', results: nil)
  end

  it 'requires an outcome receipt before completing a workflow review, including a zero-measurement review' do
    route = seed_relationship(relationship_type: 'synapse_review')
    task = Legion::Data::Model::Task.create(function_id: route[:action].id, parent_id: route[:parent][:id],
                                            relationship_id: route[:relationship].id, status: 'task.queued')
    plain = Legion::Transport::Messages::TaskUpdate.new(task_id: task.id, status: 'task.completed')
    delivery = Legion::JSON.load(plain.encode_message).merge(plain.headers.transform_keys(&:to_sym))
    expect(runner.update_status(**delivery)).to include(success: false, changed: false, reason: :outcome_mismatch)
    expect(task.refresh.values).to include(status: 'task.queued', results: nil)

    receipt = { runner_class: 'Example::Target', function: 'consume', gaia_private: false }
    report = { success: true, measured: false, checks: [], recoveries: [] }
    expect(runner.update_status(**delivery, runner_outcome: receipt, results: report)).to include(changed: true)
    expect(task.refresh[:status]).to eq('task.completed')
    expect(Legion::JSON.load(task[:results])).to eq(report)
    expect(runner.update_status(**delivery, status: 'task.exception')).to include(changed: false)
  end

  it 'retains ordinary legacy completions and plain cancellation of a review' do
    route = seed_relationship
    ordinary = Legion::Data::Model::Task.create(relationship_id: route[:relationship].id, status: 'task.queued')
    expect(runner.update_status(task_id: ordinary.id, status: 'task.completed')).to include(changed: true)
    route[:relationship].update(relationship_type: 'synapse_review')
    cancelled = Legion::Data::Model::Task.create(relationship_id: route[:relationship].id, status: 'task.queued', cancelled_at: Time.now)
    expect(runner.update_status(task_id: cancelled.id, status: 'task.completed')).to include(changed: true)
    expect(cancelled.refresh[:status]).to eq('task.cancelled')
  end

  it 'honors an explicit expected status on the public model' do
    task = Legion::Data::Model::Task.create(status: 'task.running')
    expect(runner.update_status(task_id: task.id, status: 'task.expired', expected_status: 'task.queued')).to include(changed: false)
    expect(task.refresh[:status]).to eq('task.running')
  end

  it 'requires a supplied running scope to match the task even when the old schema has no attempt or token' do
    task = Legion::Data::Model::Task.create(status: 'task.queued', tenant_id: 'scope')
    fields = { task_id: task.id, status: 'task.running' }
    expect(runner.update_status(**fields, tenant_id: 'other')).to include(changed: false, reason: :tenant_mismatch)
    expect(runner.update_status(**fields, tenant_id: nil)).to include(changed: false, reason: :tenant_mismatch)
    expect(runner.update_status(**fields, token: 'foreign')).to include(changed: false, reason: :token_mismatch)
    expect(runner.update_status(**fields, attempt_id: 'foreign')).to include(changed: false, reason: :attempt_mismatch)
    expect(task.refresh.status).to eq('task.queued')
    expect(runner.update_status(**fields)).to include(success: true, changed: true)
    expect(task.refresh.status).to eq('task.running')
  end

  it 'checks a running TaskUpdate from the wire against the active token, tenant and attempt' do
    TASKER_SPEC_DB.alter_table(:tasks) do
      add_column :execution_token, String
      add_column :attempt_id, Integer
    end
    task = Legion::Data::Model::Task.create(status: 'task.queued', tenant_id: 'one')
    Legion::Data::Model::Task.where(id: task.id).update(execution_token: 'claim', attempt_id: 8)
    message = Legion::Transport::Messages::TaskUpdate.new(task_id: task.id, status: 'task.running', tenant_id: 'one', token: 'claim', attempt_id: '8')
    fields = Legion::JSON.load(Legion::JSON.dump(message.message))
    expect(runner.update_status(**fields, token: 'other')).to include(changed: false, reason: :token_mismatch)
    expect(runner.update_status(**fields, tenant_id: 'other')).to include(changed: false, reason: :tenant_mismatch)
    expect(runner.update_status(**fields, attempt_id: 7)).to include(changed: false, reason: :attempt_mismatch)
    expect(task.refresh.status).to eq('task.queued')
    expect(runner.update_status(**fields)).to include(success: true, changed: true)
    expect(task.refresh.status).to eq('task.running')
  end

  it 'does not mark a reassigned task as running after scope validation' do
    task = Legion::Data::Model::Task.create(status: 'task.queued', tenant_id: 'one')
    allow(runner).to receive(:tasker_update_values).and_wrap_original do |original, **fields|
      Legion::Data::Model::Task.where(id: task.id).update(tenant_id: 'two')
      original.call(**fields)
    end
    expect(runner.update_status(task_id: task.id, tenant_id: 'one', status: 'task.running')).to include(changed: false)
    expect(task.refresh.values).to include(status: 'task.queued', tenant_id: 'two')
  end

  it 'updates the requested task status and serializes its result' do
    task = Legion::Data::Model::Task.create(status: 'task.running')
    other = Legion::Data::Model::Task.create(status: 'task.queued')

    expect(runner.update_status(task_id: task.id, status: 'task.completed', results: { answer: 42 }))
      .to include(success: true, changed: true, task_id: task.id)
    expect(task.refresh[:status]).to eq('task.completed')
    expect(Legion::JSON.load(task[:results])).to eq(answer: 42)
    expect(other.refresh[:status]).to eq('task.queued')
  end

  it 'preserves serialized JSON and updates payload and arguments on the same row' do
    task = Legion::Data::Model::Task.create(status: 'task.queued')
    payload = Legion::JSON.dump(message: 'hello')
    expect(runner.update_status(task_id: task.id, payload: payload, function_args: { x: 1 })).to include(changed: true)
    expect(task.refresh[:payload]).to eq(payload)
    expect(Legion::JSON.load(task[:function_args])).to eq(x: 1)
    expect(runner.update_status(task_id: task.id)).to include(success: true, changed: false)
  end

  it 'persists cancellation without an execution claim' do
    task = Legion::Data::Model::Task.create(status: 'task.delayed')
    now = Time.now
    runner.update_status(task_id: task.id, status: 'task.cancelled', cancelled_at: now)
    expect(task.refresh[:status]).to eq('task.cancelled')
    expect(task[:cancelled_at]).to be_within(0.01).of(now)
  end

  it 'finishes a timestamp-only cancellation and ignores late results, including metadata-only updates' do
    task = Legion::Data::Model::Task.create(status: 'task.running', payload: '{"value":1}')
    expect(runner.update_status(task_id: task.id, cancelled_at: Time.now, results: { reason: 'cancelled' })).to include(changed: true)
    snapshot = task.refresh.values.dup
    expect(snapshot[:status]).to eq('task.cancelled')
    expect(Legion::JSON.load(snapshot[:results])).to eq(reason: 'cancelled')
    expect(runner.update_status(task_id: task.id, status: 'task.completed', results: { late: true })).to include(changed: false)
    expect(runner.update_status(task_id: task.id, cancelled_at: nil, payload: {}, results: {})).to include(changed: false)
    expect(task.refresh.values).to eq(snapshot)
  end

  it 'preserves a cancellation marker set by another writer when a late completion arrives' do
    task = Legion::Data::Model::Task.create(status: 'task.running', cancelled_at: Time.now, results: '{"prior":true}')
    expect(runner.update_status(task_id: task.id, status: 'task.completed', results: { late: true })).to include(changed: true)
    expect(task.refresh.values).to include(status: 'task.cancelled', results: '{"prior":true}')
    expect(runner.update_status(task_id: task.id, status: 'task.completed')).to include(changed: false)
  end

  it 'leaves the original skipped row intact when a result arrives without a status' do
    task = Legion::Data::Model::Task.create(status: 'task.skipped', results: '{"valid":false}')
    expect(runner.update_status(task_id: task.id, results: { late: true }, function_args: { value: 1 })).to include(changed: false)
    expect(task.refresh.values).to include(status: 'task.skipped', results: '{"valid":false}', function_args: nil)
  end

  it 'still requires a matching token on databases that retain the legacy column' do
    TASKER_SPEC_DB.alter_table(:tasks) { add_column :execution_token, String }
    task = Legion::Data::Model::Task.create(status: 'task.running')
    Legion::Data::Model::Task.where(id: task.id).update(execution_token: 'expected')
    refusal = runner.update_status(task_id: task.id, status: 'task.completed', token: 'other')
    expect(refusal).to include(success: false, changed: false, reason: :token_mismatch)
    expect(task.refresh[:status]).to eq('task.running')
    expect(runner.update_status(task_id: task.id, status: 'task.completed', token: 'expected')).to include(changed: true)
  end

  it 'reports a missing task without creating a replacement' do
    expect(runner.update_status(task_id: -1, status: 'task.completed')).to include(success: false, changed: false, reason: :missing)
  end

  it 'propagates a database update failure instead of reporting persistence success' do
    task = Legion::Data::Model::Task.create(status: 'task.running')
    TASKER_SPEC_DB.run("CREATE TRIGGER reject_task_update BEFORE UPDATE ON tasks BEGIN SELECT RAISE(FAIL, 'task update rejected'); END")
    expect { runner.update_status(task_id: task.id, status: 'task.completed') }.to raise_error(Sequel::DatabaseError, /task update rejected/)
  ensure
    TASKER_SPEC_DB.run('DROP TRIGGER IF EXISTS reject_task_update')
  end

  context 'with a remote runner outcome' do
    let(:fixture) { seed_relationship }
    let(:task) { Legion::Data::Model::Task[fixture[:parent][:id]].update(status: 'task.running', tenant_id: 'tenant') }
    let(:receipt) { { runner_class: 'Example::Source', function: 'produce', gaia_private: false, attempt_id: 'attempt' } }
    let(:options) { { task_id: task.id, status: 'task.completed', tenant_id: 'tenant', runner_outcome: receipt } }

    before { stub_const('Legion::Events', spy('Events')) }

    it 'rejects an unverified runner, function, tenant or privacy flag before writing anything' do
      [nil, {}, receipt.merge(gaia_private: 'false'),
       receipt.merge(runner_class: 'Example::Target'), receipt.merge(function: 'consume')].each do |invalid|
        expect(runner.update_status(**options, runner_outcome: invalid)).to include(changed: false, reason: :outcome_mismatch)
      end
      [options.except(:tenant_id), options.merge(tenant_id: nil), options.merge(tenant_id: 'other')].each do |fields|
        update = Legion::Transport::Messages::TaskUpdate.new(**fields)
        delivery = Legion::JSON.load(update.encode_message).merge(update.headers.transform_keys(&:to_sym))
        expect(runner.update_status(**delivery)).to include(changed: false, reason: :outcome_mismatch)
      end
      task.update(function_id: nil)
      expect(runner.update_status(**options)).to include(changed: false, reason: :outcome_mismatch)
      expect(task.refresh[:status]).to eq('task.running')
      expect(Legion::Events).not_to have_received(:emit)
    end

    it 'rejects stale ownership on a schema with an execution token' do
      TASKER_SPEC_DB.alter_table(:tasks) { add_column :execution_token, String }
      Legion::Data::Model::Task.where(id: task.id).update(execution_token: 'new')
      expect(runner.update_status(**options, token: 'old')).to include(changed: false, reason: :token_mismatch)
      expect(task.refresh[:status]).to eq('task.running')
    end

    context 'with a committing database', :committed_updates do
      after do
        extension_id = fixture[:trigger].runner[:extension_id]
        Legion::Data::Model::Task.where(id: fixture[:parent][:id]).delete
        fixture[:relationship].delete
        Legion::Data::Model::Function.where(id: [fixture[:trigger].id, fixture[:action].id]).delete
        Legion::Data::Model::Runner.where(extension_id: extension_id).delete
        Legion::Data::Model::Extension.where(id: extension_id).delete
      end

      it 'decodes a TaskUpdate and emits one confirmed event, even on redelivery' do
        update = Legion::Transport::Messages::TaskUpdate.new(**options, results: { value: 42 })
        delivery = Legion::JSON.load(update.encode_message).merge(update.headers.transform_keys(&:to_sym))
        expect(update.routing_key).to eq('task.update')
        expect(delivery[:runner_outcome]).to eq(receipt)
        expect(runner.update_status(**delivery)).to include(changed: true)
        expect(runner.update_status(**delivery)).to include(changed: false)
        expect(Legion::JSON.load(task.refresh[:results])).to eq(value: 42)
        expect(Legion::Events).to have_received(:emit).with('task.completed', **receipt, task_id: task.id,
                                                             status: 'task.completed', tenant_id: 'tenant').once
      end

      it 'preserves an unscoped task receiving a scoped ordinary receipt without a legacy privacy marker' do
        task.update(tenant_id: nil)
        ordinary = receipt.except(:gaia_private).merge(outcome_code: 'completed')
        update = Legion::Transport::Messages::TaskUpdate.new(**options, runner_outcome: ordinary, results: { value: 42 })
        delivery = Legion::JSON.load(update.encode_message).merge(update.headers.transform_keys(&:to_sym))
        expect(runner.update_status(**delivery)).to include(changed: true)
        expect(runner.update_status(**delivery)).to include(changed: false)
        expect(Legion::JSON.load(task.refresh[:results])).to eq(value: 42)
        expect(Legion::Events).to have_received(:emit).once.with('task.completed', **ordinary, task_id: task.id,
                                                                               status: 'task.completed', tenant_id: 'tenant')
      end

      it 'publishes the committed diagnostic once and detaches it from the reused delivery' do
        update = Legion::Transport::Messages::TaskUpdate.new(**options, status:         'task.failed',
                                                                        runner_outcome: receipt.merge(outcome_code: 'validation_failed'))
        delivery = Legion::JSON.load(update.encode_message).merge(update.headers.transform_keys(&:to_sym))
        TASKER_SPEC_DB.transaction do
          expect(runner.update_status(**delivery)).to include(changed: true)
          delivery[:runner_outcome][:outcome_code].replace('generation_failed')
          expect(Legion::Events).not_to have_received(:emit)
        end
        expect(runner.update_status(**delivery)).to include(changed: false)
        expect(task.refresh[:status]).to eq('task.failed')
        expect(Legion::Events).to have_received(:emit).once.with(
          'task.failed', hash_including(task_id: task.id, status: 'task.failed', outcome_code: 'validation_failed')
        )
      end

      it 'never publishes a private diagnostic code' do
        runner.update_status(**options, status:         'task.failed',
                                        runner_outcome: receipt.merge(gaia_private: true, outcome_code: 'validation_failed'))
        expect(task.refresh[:status]).to eq('task.failed')
        expect(Legion::Events).to have_received(:emit).once.with('task.failed', hash_including(gaia_private: true))
        expect(Legion::Events).not_to have_received(:emit).with('task.failed', hash_including(outcome_code: anything))
      end

      it 'waits for the outer commit and discards an outcome rolled back to a savepoint' do
        task_id = task.id
        TASKER_SPEC_DB.transaction do
          TASKER_SPEC_DB.transaction(savepoint: true, rollback: :always) { runner.update_status(**options) }
          expect(task.refresh[:status]).to eq('task.running')
          runner.update_status(**options, status: 'task.exception')
          expect(Legion::Events).not_to have_received(:emit)
        end
        expect(Legion::Events).to have_received(:emit).once.with('task.failed', hash_including(task_id: task_id, status: 'task.exception'))
      end

      it 'does not report a result superseded before commit' do
        TASKER_SPEC_DB.transaction do
          runner.update_status(**options)
          task.update(status: 'task.cancelled', cancelled_at: Time.now)
        end
        expect(Legion::Events).not_to have_received(:emit)
      end

      it 'keeps the committed identity and status when a caller reuses the delivery before commit' do
        task_id = task.id
        attempt = +'original-attempt'
        TASKER_SPEC_DB.transaction do
          reply = runner.update_status(**options, status: +'task.completed', runner_outcome: receipt.merge(attempt_id: attempt))
          attempt.replace('next-attempt')
          reply[:updates][:status].replace('task.cancelled')
        end
        expect(Legion::Events).to have_received(:emit).with('task.completed', hash_including(task_id: task_id, attempt_id: 'original-attempt'))
      end

      it 'reports the persisted cancellation without writing a late result' do
        task.update(cancelled_at: Time.now)
        expect(runner.update_status(**options, results: { stale: true })).to include(changed: true)
        expect(task.refresh.values).to include(status: 'task.cancelled', results: nil)
        expect(Legion::Events).to have_received(:emit).once.with('task.cancelled', hash_including(status: 'task.cancelled'))
      end

      it 'preserves a private skip and omits an absent attempt ID from the event' do
        runner.update_status(**options, status: 'task.skipped', results: { ignored: true },
                                        runner_outcome: receipt.except(:attempt_id).merge(gaia_private: true))
        expect(task.refresh.values).to include(status: 'task.skipped', results: nil)
        expect(Legion::Events).to have_received(:emit).with('task.skipped', task_id: task.id, status: 'task.skipped',
                                                                           runner_class: 'Example::Source', function: 'produce',
                                                                           tenant_id: 'tenant', gaia_private: true)
      end

      it 'does not emit for an unmarked status update or a late completion of that task' do
        runner.update_status(task_id: task.id, status: 'task.failed')
        expect(runner.update_status(**options)).to include(changed: false)
        expect(task.refresh[:status]).to eq('task.failed')
        expect(Legion::Events).not_to have_received(:emit)
      end
    end
  end
end

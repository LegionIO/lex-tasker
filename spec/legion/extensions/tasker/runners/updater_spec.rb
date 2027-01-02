# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/runners/updater'
require 'legion/extensions/tasker/runners/task_manager'
require 'legion/transport/messages/task_update'

RSpec.describe Legion::Extensions::Tasker::Runners::Updater do
  subject(:runner) { described_class }

  context 'with a native receiver claim' do
    let(:fixture) { seed_bound_graph }
    let(:binding) do
      { chain_id: fixture[:chain].id, chain_name: fixture[:chain][:name], root_function_id: fixture[:trigger].id,
        scope_kind: 'application', scope_ref: 'example', tenant_id: 'tenant',
        graph_revision: Legion::Extensions::Tasker::Runners::TaskManager.graph_revision(chain_id:  fixture[:chain].id,
                                                                                        tenant_id: 'tenant').fetch(:graph_revision) }
    end
    let(:context) { { tenant_id: 'tenant', chain_id: fixture[:chain].id, entry_binding: binding } }
    let(:task) do
      row = Legion::Data::Model::Task.create(function_id: fixture[:trigger].id, status: 'task.queued', tenant_id: 'tenant',
                                             function_args: Legion::JSON.dump({ value: 1 }))
      options = { task_id: row.id, function_id: fixture[:trigger].id, runner_class: 'Example::Source', function: 'produce',
                  runner_routing_key: 'example.source.produce', routing_key: 'example.source.produce', args: { value: 1 },
                  tenant_id: 'tenant', chain_id: fixture[:chain].id }
      row.update(payload: Legion::JSON.dump({ message_type: Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic),
                                             options: options, entry_binding: binding, publication: { retained: true } }))
    end

    it 'gives one pickup execution permission and retains the same claim on replay' do
      fields = { task_id: task.id, function_id: fixture[:trigger].id, args: { value: 1 }, context: context }
      receipts = Array.new(2) { Thread.new { runner.claim_execution(**fields) } }.map(&:value)
      expect(receipts.count { |receipt| receipt[:may_execute] }).to eq(1)
      winner = receipts.find { |receipt| receipt[:may_execute] }
      expect(winner).to include(success: true, claimed: true, status: 'task.running', attempt_id: a_kind_of(String), execution_token: a_kind_of(String))
      expect(runner.claim_execution(**fields)).to include(may_execute: false, attempt_id: winner[:attempt_id])
      expect(Legion::JSON.load(task.refresh[:payload])).to include(entry_binding: binding, publication: { retained: true })
      owner = { task_id: task.id, token: winner[:execution_token], attempt_id: winner[:attempt_id],
                function_id: fixture[:trigger].id, tenant_id: 'tenant' }
      expect(runner.update_status(**owner, payload: { observed: true })).to include(changed: true)
      expect(Legion::JSON.load(task.refresh[:payload])).to include(entry_binding: binding, publication: { retained: true },
                                                                   execution: winner.slice(:attempt_id, :execution_token), observed: true)
      expect(runner.update_status(**owner, payload: { execution: { attempt_id: 'foreign' } })).to include(changed: false, reason: :payload_mismatch)
      wrong = { task_id: task.id, status: 'task.completed', token: 'foreign', attempt_id: winner[:attempt_id],
                function_id: fixture[:trigger].id, tenant_id: 'tenant' }
      expect(runner.update_status(**wrong, results: { late: true })).to include(changed: false, reason: :token_mismatch)
      fixture[:trigger].update(name: 'changed_after_pickup')
      receipt = { runner_class: 'Example::Source', function: 'produce', attempt_id: winner[:attempt_id] }
      expect(runner.update_status(**wrong, token: winner[:execution_token], results: { value: 2 }, runner_outcome: receipt)).to include(changed: true)
      expect(runner.claim_execution(**fields)).to include(may_execute: false, status: 'task.completed')
    end

    it 'retains opaque source metadata on the original canonical receiver through claim and completion' do
      metadata = { source: 'scheduler', schedule_id: 31, occurrence_id: 42, definition_version: 5 }
      saved = Legion::JSON.load(task[:payload])
      saved[:options].merge!(metadata)
      task.update(payload: Legion::JSON.dump(saved))
      fields = { task_id: task.id, function_id: fixture[:trigger].id, args: { value: 1 }, context: context }
      claim = runner.claim_execution(**fields)
      expect(claim).to include(success: true, claimed: true, may_execute: true)
      expect(runner.update_status(task_id: task.id, status: 'task.completed', function_id: fixture[:trigger].id, tenant_id: 'tenant',
                                  token: claim[:execution_token], attempt_id: claim[:attempt_id], results: { value: 2 })).to include(changed: true)
      expect(runner.claim_execution(**fields)).to include(may_execute: false, status: 'task.completed')
      expect(Legion::JSON.load(task.refresh[:payload])).to include(saved)
    end

    it 'refuses a remote pickup when the bound root itself is local only' do
      fixture[:trigger].update(remote_invocable: false)
      expect(runner.claim_execution(task_id: task.id, function_id: fixture[:trigger].id, args: { value: 1 }, context: context))
        .to include(success: false, may_execute: false, reason: :target_unavailable)
      expect(task.refresh[:status]).to eq('task.queued')
    end

    it 'refuses forged target, scope, input and incoming attempt identities before claiming' do
      fields = { task_id: task.id, function_id: fixture[:trigger].id, args: { value: 1 }, context: context }
      [fields.merge(function_id: fixture[:action].id), fields.merge(args: { value: 2 }),
       fields.merge(context: context.merge(tenant_id: 'other')), fields.merge(context: context.merge(execution_token: 'parent'))].each do |invalid|
        expect(runner.claim_execution(**invalid)).to include(success: false, claimed: false, may_execute: false)
      end
      expect(task.refresh[:status]).to eq('task.queued')
      expect(Legion::JSON.load(task[:payload])).not_to have_key(:execution)
      payload = Legion::JSON.load(task[:payload])
      task.update(payload: Legion::JSON.dump(payload.merge(relationship_type: 'unsupported-example')))
      expect(runner.claim_execution(**fields)).to include(success: false, claimed: false, may_execute: false, reason: :unsupported_relationship_type)
      expect(task.refresh[:status]).to eq('task.queued')
    end
  end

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

  it 'keeps ordinary untyped terminal updates independent of relationship policy' do
    route = seed_relationship(relationship_type: 'unsupported-example')
    task = Legion::Data::Model::Task.create(function_id: route[:action].id, parent_id: route[:parent][:id],
                                            relationship_id: route[:relationship].id, status: 'task.queued')
    plain = Legion::Transport::Messages::TaskUpdate.new(task_id: task.id, status: 'task.completed')
    delivery = Legion::JSON.load(plain.encode_message).merge(plain.headers.transform_keys(&:to_sym))
    report = { success: true, values: [] }
    expect(runner.update_status(**delivery, results: report)).to include(success: true, changed: true)
    expect(task.refresh[:status]).to eq('task.completed')
    expect(Legion::JSON.load(task[:results])).to eq(report)
    expect(runner.update_status(**delivery, status: 'task.exception')).to include(changed: false)
  end

  it 'retains ordinary legacy completions and plain cancellation' do
    route = seed_relationship
    ordinary = Legion::Data::Model::Task.create(relationship_id: route[:relationship].id, status: 'task.queued')
    expect(runner.update_status(task_id: ordinary.id, status: 'task.completed')).to include(changed: true)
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
    migrate_tasker_fixture(name: 'legacy_claims')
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
    payload = Legion::JSON.dump({ message: 'hello' })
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

  it 'does not promote caller-staged business payload into native execution evidence' do
    task = Legion::Data::Model::Task.create(status: 'task.queued')
    caller_values = { execution: { attempt_id: 'not-issued', execution_token: 'not-issued' } }
    expect(runner.update_status(task_id: task.id, payload: caller_values)).to include(changed: true)
    canonical = caller_values.merge(message_type: 'dynamic', options: {})
    expect(runner.update_status(task_id: task.id, payload: canonical)).to include(success: false, changed: false, reason: :payload_mismatch)
    expect(Legion::JSON.load(task.refresh[:payload])).to eq(caller_values)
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
    migrate_tasker_fixture(name: 'legacy_claims')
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
    migrate_tasker_fixture(name: 'reject_task_update')
    expect { runner.update_status(task_id: task.id, status: 'task.completed') }.to raise_error(Sequel::DatabaseError, /task update rejected/)
  end

  context 'with a remote runner outcome' do
    let(:fixture) { seed_relationship }
    let(:task) { Legion::Data::Model::Task[fixture[:parent][:id]].update(status: 'task.running', tenant_id: 'tenant') }
    let(:receipt) { { runner_class: 'Example::Source', function: 'produce', attempt_id: 'attempt' } }
    let(:options) { { task_id: task.id, status: 'task.completed', tenant_id: 'tenant', runner_outcome: receipt } }

    before { stub_const('Legion::Events', spy('Events')) }

    it 'rejects an unverified runner, function or tenant before writing anything' do
      [nil, {}, receipt.merge(runner_class: 'Example::Target'), receipt.merge(function: 'consume')].each do |invalid|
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

    it 'keeps a committed ordinary receipt when the event bus fails and rejects conflicting identity' do
      expect(runner.update_status(**options, function_id: fixture[:action].id)).to include(changed: false, reason: :target_mismatch)
      expect(runner.update_status(**options, attempt_id: 'other')).to include(changed: false, reason: :outcome_mismatch)
      allow(Legion::Events).to receive(:emit).and_raise('observer unavailable')
      expect(runner.update_status(**options, results: { value: 42 })).to include(success: true, changed: true)
      expect(runner.update_status(**options)).to include(success: true, changed: false)
      expect(Legion::JSON.load(task.refresh[:results])).to eq(value: 42)
      expect(Legion::Events).to have_received(:emit).once
    end

    it 'rejects stale ownership on a schema with an execution token' do
      migrate_tasker_fixture(name: 'legacy_claims')
      Legion::Data::Model::Task.where(id: task.id).update(execution_token: 'new')
      expect(runner.update_status(**options, token: 'old')).to include(changed: false, reason: :token_mismatch)
      expect(task.refresh[:status]).to eq('task.running')
    end

    context 'with native single-write outcomes', :committed_updates do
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

      it 'preserves an unscoped task receiving a scoped ordinary receipt' do
        task.update(tenant_id: nil)
        ordinary = receipt.merge(outcome_code: 'completed')
        update = Legion::Transport::Messages::TaskUpdate.new(**options, runner_outcome: ordinary, results: { value: 42 })
        delivery = Legion::JSON.load(update.encode_message).merge(update.headers.transform_keys(&:to_sym))
        expect(runner.update_status(**delivery)).to include(changed: true)
        expect(runner.update_status(**delivery)).to include(changed: false)
        expect(Legion::JSON.load(task.refresh[:results])).to eq(value: 42)
        expect(Legion::Events).to have_received(:emit).once.with('task.completed', **ordinary, task_id: task.id,
                                                                               status: 'task.completed', tenant_id: 'tenant')
      end

      it 'emits a validated diagnostic once and detaches it from reused delivery fields' do
        update = Legion::Transport::Messages::TaskUpdate.new(**options, status:         'task.failed',
                                                                        runner_outcome: receipt.merge(outcome_code: 'validation_failed'))
        delivery = Legion::JSON.load(update.encode_message).merge(update.headers.transform_keys(&:to_sym))
        expect(runner.update_status(**delivery)).to include(changed: true)
        delivery[:runner_outcome][:outcome_code].replace('generation_failed')
        expect(runner.update_status(**delivery)).to include(changed: false)
        expect(task.refresh[:status]).to eq('task.failed')
        expect(Legion::Events).to have_received(:emit).once.with(
          'task.failed', hash_including(task_id: task.id, status: 'task.failed', outcome_code: 'validation_failed')
        )
      end

      it 'omits arbitrary diagnostic text while retaining a valid terminal outcome' do
        runner.update_status(**options, status: 'task.failed', runner_outcome: receipt.merge(outcome_code: 'free form error'))
        expect(task.refresh[:status]).to eq('task.failed')
        expect(Legion::Events).to have_received(:emit).once.with('task.failed', hash_including(task_id: task.id))
        expect(Legion::Events).not_to have_received(:emit).with('task.failed', hash_including(outcome_code: anything))
      end

      it 'does not credit a conditional update that loses to another writer' do
        allow(runner).to receive(:tasker_update_values).and_wrap_original do |original, **fields|
          task.update(status: 'task.cancelled', cancelled_at: Time.now)
          original.call(**fields)
        end
        expect(runner.update_status(**options)).to include(changed: false)
        expect(task.refresh[:status]).to eq('task.cancelled')
        expect(Legion::Events).not_to have_received(:emit)
      end

      it 'does not report an outcome whose refreshed status no longer matches its write' do
        task_id = task.id
        allow_any_instance_of(Legion::Data::Model::Task).to receive(:refresh).and_wrap_original do |original, **fields|
          Legion::Data::Model::Task.where(id: task_id).update(status: 'task.cancelled')
          original.call(**fields)
        end
        expect(runner.update_status(**options)).to include(changed: true)
        expect(Legion::Events).not_to have_received(:emit)
      end

      it 'keeps event identity detached from a caller reusing its update result' do
        attempt = +'original-attempt'
        reply = runner.update_status(**options, status: +'task.completed', runner_outcome: receipt.merge(attempt_id: attempt))
        attempt.replace('next-attempt')
        reply[:updates][:status].replace('task.cancelled')
        expect(Legion::Events).to have_received(:emit).with('task.completed', hash_including(task_id: task.id, attempt_id: 'original-attempt'))
      end

      it 'reports the persisted cancellation without writing a late result' do
        task.update(cancelled_at: Time.now)
        expect(runner.update_status(**options, results: { stale: true })).to include(changed: true)
        expect(task.refresh.values).to include(status: 'task.cancelled', results: nil)
        expect(Legion::Events).to have_received(:emit).once.with('task.cancelled', hash_including(status: 'task.cancelled'))
      end

      it 'persists an ordinary skip result and omits an absent attempt ID from the event' do
        runner.update_status(**options, status: 'task.skipped', results: { ignored: true }, runner_outcome: receipt.except(:attempt_id))
        expect(task.refresh[:status]).to eq('task.skipped')
        expect(Legion::JSON.load(task[:results])).to eq(ignored: true)
        expect(Legion::Events).to have_received(:emit).with('task.skipped', task_id: task.id, status: 'task.skipped',
                                                                           runner_class: 'Example::Source', function: 'produce', tenant_id: 'tenant')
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

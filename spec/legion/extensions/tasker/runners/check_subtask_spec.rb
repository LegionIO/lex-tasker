# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/runners/check_subtask'
require 'legion/extensions/tasker/runners/fetch_delayed'
require 'legion/transport/messages/check_subtask'

RSpec.describe Legion::Extensions::Tasker::Runners::CheckSubtask do
  subject(:runner) { described_class }

  before do
    @received = bind_task_receiver(exchange: 'example')
    @staged = bind_task_receiver(exchange: 'task')
  end

  it 'accepts an untracked Poll result and the host symbol function with original arguments' do
    fixture = seed_relationship
    fixture[:action].runner.update(routing_key: 'example.runners.target')
    options = { runner_class: 'Example::Source', function: :produce, polling: true, tenant_id: 'tenant',
                result: { answer: 42 }, original_args: { question: 'meaning' } }
    result = runner.check_subtasks(**options)
    task = Legion::Data::Model::Task[result[:task_ids].first]
    expect(task[:parent_id]).to be_nil
    expect(Timeout.timeout(5) { @received.pop }).to include(task_id: task.id, args: { answer: 42 },
                                                            runner_routing_key: 'example.runners.target.consume',
                                                            function_args: { question: 'meaning' })
  end

  it 'does not publish inactive or local-only actions' do
    fixture = seed_relationship
    fixture[:action].update(remote_invocable: false)
    expect(runner.check_subtasks(**completion_options(fixture: fixture))).to include(created: 0)
    fixture[:action].update(remote_invocable: true, active: false)
    expect(runner.check_subtasks(**completion_options(fixture: fixture))).to include(created: 0)
    expect(@received).to be_empty
  end

  it 'creates a real child row and publishes its target arguments and lineage' do
    fixture = seed_relationship
    result = runner.check_subtasks(**completion_options(fixture: fixture))

    expect(result).to include(success: true, subtasks: 1, created: 1)
    child = Legion::Data::Model::Task[result[:task_ids].first]
    message = Timeout.timeout(5) { @received.pop }
    expect(child.values).to include(parent_id: fixture[:parent][:id], master_id: fixture[:parent][:id], status: 'task.queued', depth: 1)
    expect(message).to include(task_id: child.id, args: { value: 42 }, results: { value: 42 }, function_args: { original: 'input' },
                               principal_id: 'principal', tenant_id: 'tenant', schema: { value: 'integer' }, engine_options: { strict: true })
  end

  %i[confirm_timeout spooled failed].each do |status|
    it "retains the ordinary child without another send after #{status}" do
      fixture = seed_relationship
      input = completion_options(fixture: fixture)
      allow(Legion::Transport::Publisher).to receive(:publish).and_return(accepted: false, status: status)
      expect { runner.check_subtasks(**input) }.to raise_error(Legion::Transport::PublishRejected)
      child = Legion::Data::Model::Task.first(parent_id: fixture[:parent][:id])
      expect(child.status).to eq('task.queued')
      expect(runner.check_subtasks(**input)).to include(created: 0, task_ids: [child.id])
      expect(Legion::Extensions::Tasker::Runners::FetchDelayed.fetch).to include(dispatched: 0)
      expect(Legion::Transport::Publisher).to have_received(:publish).once
      expect(@received).to be_empty
    end
  end

  it 'retains the ordinary claim when publication is interrupted after delivery' do
    fixture = seed_relationship
    input = completion_options(fixture: fixture)
    allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |publish, **args|
      publish.call(**args)
      raise 'confirmation interrupted'
    end
    expect { runner.check_subtasks(**input) }.to raise_error('confirmation interrupted')
    child = Legion::Data::Model::Task.first(parent_id: fixture[:parent][:id])
    expect(child.status).to eq('task.queued')
    expect(@received.pop(timeout: 1)).to include(task_id: child.id)
    expect(runner.check_subtasks(**input)).to include(created: 0, task_ids: [child.id])
    expect(Legion::Transport::Publisher).to have_received(:publish).once
    expect(@received).to be_empty
  end

  it 'retries the same ordinary child after a definite negative acknowledgement' do
    fixture = seed_relationship
    input = completion_options(fixture: fixture)
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(accepted: false, status: :nacked)
    expect { runner.check_subtasks(**input) }.to raise_error(Legion::Transport::PublishRejected)
    child = Legion::Data::Model::Task.first(parent_id: fixture[:parent][:id])
    expect(child.status).to eq('task.delayed')
    allow(Legion::Transport::Publisher).to receive(:publish).and_call_original
    expect(runner.check_subtasks(**input)).to include(created: 0, task_ids: [child.id])
    expect(@received.pop(timeout: 1)).to include(task_id: child.id)
  end

  it 'routes a short explicit transformation to the transformer stage' do
    fixture = seed_relationship(engine: 'erb', transformation: '{}')
    result = runner.check_subtasks(**completion_options(fixture: fixture))
    child = Legion::Data::Model::Task[result[:task_ids].first]
    message = Timeout.timeout(5) { @staged.pop }
    expect(child[:status]).to eq('transformer.queued')
    expect(message).to include(transformation: '{}', engine: 'erb')
    expect(Legion::JSON.load(child[:payload])[:options][:routing_key]).to eq('task.subtask.transform')
  end

  it 'conditions precede transformations while retaining the later stage template' do
    fixture = seed_relationship(conditions: '{"all":[]}', transformation: '{"ok":true}', engine: 'erb')
    result = runner.check_subtasks(**completion_options(fixture: fixture))
    expect(Legion::Data::Model::Task[result[:task_ids].first][:status]).to eq('conditioner.queued')
    message = Timeout.timeout(5) { @staged.pop }
    expect(message).to include(conditions: '{"all":[]}', transformation: '{"ok":true}')
    child = Legion::Data::Model::Task[result[:task_ids].first]
    expect(Legion::JSON.load(child[:payload])[:options][:routing_key]).to eq('task.subtask.conditioner')
  end

  it 'creates a distinct child for each fanout result' do
    fixture = seed_relationship
    options = completion_options(fixture: fixture, results: [{ value: 1 }, { value: 2 }])
    first = runner.check_subtasks(**options)
    expect(first[:task_ids].uniq.length).to eq(2)
    messages = Timeout.timeout(5) { Array.new(2) { @received.pop } }
    expect(messages.map { |message| message[:args] }).to contain_exactly({ value: 1 }, { value: 2 })
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id]).count).to eq(2)
  end

  it 'rejects the entire fanout before inserting children when the configured bound is exceeded' do
    fixture = seed_relationship
    Legion::Settings.with_overlay(extensions: { tasker: { execution: { max_fanout: 1 } } }) do
      expect { runner.check_subtasks(**completion_options(fixture: fixture, results: [{ x: 1 }, { x: 2 }])) }.to raise_error(ArgumentError, /fanout/)
    end
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id]).count).to eq(0)
  end

  it 'uses persisted depth so stale message metadata cannot bypass the chain bound' do
    fixture = seed_relationship
    Legion::Data::Model::Task[fixture[:parent][:id]].update(depth: 3)
    Legion::Settings.with_overlay(extensions: { tasker: { execution: { max_depth: 3 } } }) do
      expect { runner.check_subtasks(**completion_options(fixture: fixture, depth: 0)) }.to raise_error(ArgumentError, /depth/)
    end
  end

  it 'does not continue a cancelled parent even when completion is redelivered' do
    fixture = seed_relationship
    Legion::Data::Model::Task[fixture[:parent][:id]].update(cancelled_at: Time.now)
    expect(runner.check_subtasks(**completion_options(fixture: fixture))).to include(subtasks: 0, status: 'task.cancelled')
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id]).count).to eq(0)
  end

  context 'when the worker requires a committed parent' do
    let(:fixture) { seed_relationship }
    let(:parent) { Legion::Data::Model::Task[fixture[:parent][:id]] }
    let(:options) { completion_options(fixture: fixture, required_parent_status: 'task.completed') }

    it 'lets the subscription retry an early check before any child or Synapse evaluation' do
      parent.update(status: 'task.running')
      check = Legion::Transport::Messages::CheckSubtask.new(**options)
      delivery = Legion::JSON.load(check.encode_message).merge(check.headers.transform_keys(&:to_sym))
      expect(check.routing_key).to eq('task.subtask.check')
      expect(delivery).to include(required_parent_status: 'task.completed')
      expect(runner).not_to receive(:find_subtasks)
      expect { runner.check_subtasks(**delivery) }.to raise_error(RuntimeError, /awaiting completion/)
      expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
      expect(@received).to be_empty
    end

    it 'accepts the same delivery after the update and strips execution ownership from its child' do
      TASKER_SPEC_DB.alter_table(:tasks) { add_column :execution_token, String }
      Legion::Data::Model::Task.where(id: parent.id).update(status: 'task.running', execution_token: 'current')
      delivery = options.merge(execution_token: 'current', attempt_id: 'attempt')
      expect { runner.check_subtasks(**delivery) }.to raise_error(RuntimeError, /awaiting completion/)
      Legion::Data::Model::Task.where(id: parent.id).update(status: 'task.completed')
      expect(runner.check_subtasks(**delivery)).to include(created: 1)
      expect(runner.check_subtasks(**delivery)).to include(created: 0)
      expect(@received.pop(timeout: 5).keys).not_to include(:required_parent_status, :execution_token, :attempt_id)
      expect(@received).to be_empty
    end

    it 'honors cancellation or failure between an early check and redelivery' do
      parent.update(status: 'task.running')
      expect { runner.check_subtasks(**options) }.to raise_error(RuntimeError, /awaiting completion/)
      %w[task.cancelled task.failed task.skipped task.exception].each do |status|
        parent.update(status: status)
        expect(runner.check_subtasks(**options)).to include(status: status, created: 0)
      end
      expect(@received).to be_empty
    end

    it 'drops stale or mismatched checks before task creation' do
      TASKER_SPEC_DB.alter_table(:tasks) { add_column :execution_token, String }
      Legion::Data::Model::Task.where(id: parent.id).update(tenant_id: 'tenant', execution_token: 'current')
      input = options.merge(execution_token: 'current')
      [{ execution_token: 'previous' }, { tenant_id: 'other' }, { task_id: nil }, { required_parent_status: 'task.queued' }].each do |conflict|
        expect(runner.check_subtasks(**input, **conflict)).to include(reason: :parent_mismatch, subtasks: 0)
      end
      parent.update(function_id: fixture[:action].id)
      expect(runner.check_subtasks(**input)).to include(reason: :parent_mismatch, subtasks: 0)
      expect(@received).to be_empty
    end

    it 'keeps accepting a legacy delivery without a completion prerequisite' do
      parent.update(status: 'task.running')
      expect(runner.check_subtasks(**options.except(:required_parent_status))).to include(created: 1)
    end

    it 'accepts an equivalent public result once regardless of key order and rejects later conflicting results' do
      stored = { nested: { first: 1, second: 2 }, ready: true }
      parent.update(relationship_id: fixture[:relationship].id, results: Legion::JSON.dump(stored))
      stale = options.merge(result: { nested: { first: 1, second: 3 }, ready: true }, results: stored)
      expect(runner.check_subtasks(**stale)).to include(reason: :parent_mismatch, created: 0)
      expect(@received).to be_empty
      matching = options.merge(result: { ready: true, nested: { second: 2, first: 1 } })
      first = runner.check_subtasks(**matching)
      expect(first).to include(created: 1)
      expect(runner.check_subtasks(**matching)).to include(created: 0, task_ids: first[:task_ids])
      expect(runner.check_subtasks(**stale)).to include(created: 0, subtasks: 0)
      expect(@received.pop(timeout: 5)).to include(args: stored)
      expect(@received).to be_empty
      expect(Legion::Data::Model::Task.where(parent_id: parent.id).count).to eq(1)
    end

    it 'fans out a matching saved Array once and rejects a conflicting Array' do
      stored = [{ value: 1 }, { value: 2 }]
      parent.update(relationship_id: fixture[:relationship].id, results: Legion::JSON.dump(stored))
      delivery = options.merge(result: stored)
      first = runner.check_subtasks(**delivery)
      expect(first).to include(created: 2)
      expect(runner.check_subtasks(**delivery)).to include(created: 0, task_ids: first[:task_ids])
      expect(runner.check_subtasks(**delivery, result: stored.reverse)).to include(reason: :parent_mismatch, created: 0)
      expect(Array.new(2) { @received.pop(timeout: 1)[:args] }).to eq(stored)
      expect(@received).to be_empty
    end

    it 'does not inspect a private check against a saved result' do
      parent.update(relationship_id: fixture[:relationship].id, results: Legion::JSON.dump({ ready: true }))
      expect(runner).not_to receive(:json_load)
      expect(runner).not_to receive(:find_subtasks)
      expect(runner.check_subtasks(**options, gaia_private: true)).to include(created: 0, subtasks: 0)
    end

    it 'retains legacy behavior for a completed relationship with only a stored status' do
      parent.update(relationship_id: fixture[:relationship].id)
      expect(runner.check_subtasks(**options)).to include(created: 1)
      expect(runner.check_subtasks(**options)).to include(created: 0)
    end
  end
end

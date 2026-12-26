# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/runners/check_subtask'
require 'legion/extensions/tasker/runners/fetch_delayed'
require 'legion/extensions/tasker/runners/updater'

RSpec.describe 'Optional synapse relationship integration' do
  let(:integration) { double('SynapseIntegration') }
  let(:runner) { Legion::Extensions::Tasker::Runners::CheckSubtask }
  let(:delayed) { Legion::Extensions::Tasker::Runners::FetchDelayed }
  let(:fixture) { seed_relationship(conditions: '{"all":[]}', transformation: '{"old":true}', engine: 'erb') }
  let(:source) { Legion::Data::Model::Task[fixture[:parent][:id]] }
  let(:options) { completion_options(fixture: fixture) }
  let(:evaluation_key) { "task:#{fixture[:parent][:id]}:relationship:#{fixture[:relationship].id}:child:0" }

  before do
    source.update(tenant_id: 'tenant')
    stub_const('Legion::Extensions::Synapse::Integration', integration)
    allow(integration).to receive(:attach_task).and_return(success: true)
    allow(integration).to receive(:evaluate_relationship).and_return(wrapped: true, allowed: true, result: { mapped: 7 }, signal_id: 123)
  end

  it 'evaluates before task creation and records signal correlation before direct delivery' do
    receiver = bind_task_receiver(exchange: 'example')
    expect(integration).to receive(:evaluate_relationship).with(
      relationship_id: fixture[:relationship].id, payload: { value: 42 }, evaluation_key: evaluation_key, original_args: { original: 'input' }
    ).ordered
    expect(integration).to receive(:attach_task).with(signal_id: 123, task_id: kind_of(Integer), runner_class: 'Example::Target',
                                                      function: 'consume').ordered do |task_id:, **|
      child = Legion::Data::Model::Task[task_id]
      expect(child.tenant_id).to eq(source.tenant_id)
      expect(Legion::JSON.load(child[:payload])[:options]).to include(args: { mapped: 7 }, results: { mapped: 7 }, synapse_signal_id: 123)
      expect(receiver).to be_empty
    end
    result = runner.check_subtasks(**options)
    message = Timeout.timeout(5) { receiver.pop }
    expect(message).to include(task_id: result[:task_ids].first, args: { mapped: 7 }, results: { mapped: 7 })
    expect(message.keys).not_to include(:conditions, :transformation, :engine, :synapse_signal_id, :evaluation_key)
  end

  it 'accepts a tracked, unscoped parent with an unscoped delivery' do
    source.update(tenant_id: nil)
    receiver = bind_task_receiver(exchange: 'example', tenant_id: nil)
    child = Legion::Data::Model::Task[runner.check_subtasks(**options.except(:tenant_id))[:task_ids].first]
    expect(child.tenant_id).to be_nil
    expect(receiver.pop(timeout: 2)).to include(task_id: child.id)
  end

  it 'withholds inputs when the reported scope is missing, changed or absent on the parent' do
    receiver = bind_task_receiver(exchange: 'example')
    expect(runner.check_subtasks(**options.except(:tenant_id))).to include(created: 0)
    expect(runner.check_subtasks(**options, tenant_id: 'another')).to include(created: 0)
    source.update(tenant_id: nil)
    expect(runner.check_subtasks(**options)).to include(created: 0)
    expect(integration).to have_received(:evaluate_relationship).with(
      hash_including(scope_mismatch: true, payload: {}, original_args: {})
    ).exactly(3).times
    expect(integration).not_to have_received(:attach_task)
    expect(Legion::Data::Model::Task.where(parent_id: source.id)).to be_empty
    expect(receiver).to be_empty
  end

  it 'rechecks the parent scope after evaluation and before inserting a child' do
    receiver = bind_task_receiver(exchange: 'example')
    allow(integration).to receive(:evaluate_relationship) do
      source.update(tenant_id: nil)
      { wrapped: true, allowed: true, result: { mapped: 7 }, signal_id: 123 }
    end
    expect(runner.check_subtasks(**options)).to include(created: 0)
    expect(integration).not_to have_received(:attach_task)
    expect(Legion::Data::Model::Task.where(parent_id: source.id)).to be_empty
    expect(receiver).to be_empty
  end

  it 'keeps a pending child untouched when a replay reports a different tenant' do
    expect { runner.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected)
    child = Legion::Data::Model::Task.first(parent_id: source.id)
    receiver = bind_task_receiver(exchange: 'example')
    expect(runner.check_subtasks(**options, tenant_id: 'another')).to include(created: 0, subtasks: 0)
    expect(child.refresh.status).to eq('task.delayed')
    expect(receiver).to be_empty
    expect(delayed.fetch(now: child.created + 1)).to include(dispatched: 1)
    expect(receiver.pop(timeout: 2)).to include(task_id: child.id, tenant_id: 'tenant')
  end

  %i[parent child].each do |changed|
    it "blocks a retry when the #{changed} tenant changed after creation" do
      fixture[:relationship].update(delay: 10)
      child = Legion::Data::Model::Task[runner.check_subtasks(**options)[:task_ids].first]
      expect(child.tenant_id).to eq('tenant')
      (changed == :parent ? source : child).update(tenant_id: nil)
      receiver = bind_task_receiver(exchange: 'example')
      expect(delayed.fetch(now: child.created + 11)).to include(dispatched: 0)
      expect(child.refresh.status).to eq('task.blocked')
      expect(receiver).to be_empty
    end
  end

  it 'does not create a child for a rejected evaluation' do
    allow(integration).to receive(:evaluate_relationship).and_return(wrapped: true, allowed: false)
    expect(runner.check_subtasks(**options)).to include(subtasks: 0, created: 0)
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id])).to be_empty
    expect(integration).not_to have_received(:attach_task)
  end

  it 'passes distinct, repeatable evaluation keys for identical fanout results and retains the original runner input' do
    recorded = []
    allow(integration).to receive(:evaluate_relationship) do |evaluation_key:, original_args:, **|
      recorded << [evaluation_key, original_args]
      { wrapped: true, allowed: false }
    end
    input = options.merge(original_args: { actual: 'input' }, results: [{ count: 1 }, { count: 1 }])
    2.times { expect(runner.check_subtasks(**input)).to include(created: 0) }
    pair = [evaluation_key, evaluation_key.sub(/:0\z/, ':1')]
    expect(recorded.map(&:first)).to eq(pair * 2)
    expect(recorded.map(&:last).uniq).to eq([{ actual: 'input' }])
  end

  it 'keeps independent untracked polls free of a shared evaluation key' do
    allow(integration).to receive(:evaluate_relationship).and_return(wrapped: true, allowed: false)
    2.times { runner.check_subtasks(**options.except(:task_id)) }
    expect(integration).to have_received(:evaluate_relationship).with(hash_including(evaluation_key: nil)).twice
  end

  it 'honors a cancellation that arrives during evaluation' do
    allow(integration).to receive(:evaluate_relationship) do
      Legion::Data::Model::Task[fixture[:parent][:id]].update(cancelled_at: Time.now)
      { wrapped: true, allowed: true, result: { mapped: 7 }, signal_id: 123 }
    end
    expect(runner.check_subtasks(**options)).to include(subtasks: 0, created: 0)
    expect(integration).not_to have_received(:attach_task)
  end

  it 'rechecks execution ownership before inserting a child after evaluation' do
    TASKER_SPEC_DB.alter_table(:tasks) { add_column :execution_token, String }
    parent = Legion::Data::Model::Task.where(id: fixture[:parent][:id])
    parent.update(execution_token: 'first')
    allow(integration).to receive(:evaluate_relationship) do
      parent.update(execution_token: 'replacement')
      { wrapped: true, allowed: true, result: { mapped: 7 }, signal_id: 123 }
    end
    result = runner.check_subtasks(**options, execution_token: 'first', required_parent_status: 'task.completed')
    expect(result).to include(subtasks: 0, created: 0)
    expect(integration).not_to have_received(:attach_task)
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id])).to be_empty
  end

  it 'checks the public relationship result before evaluation and again at child insertion' do
    parent = Legion::Data::Model::Task[fixture[:parent][:id]]
    parent.update(relationship_id: fixture[:relationship].id, results: Legion::JSON.dump({ value: 42 }))
    marked = options.merge(required_parent_status: 'task.completed')
    expect(runner.check_subtasks(**marked, result: { value: 5 })).to include(created: 0)
    expect(integration).not_to have_received(:evaluate_relationship)
    allow(integration).to receive(:evaluate_relationship) do
      parent.update(results: Legion::JSON.dump({ value: 6 }))
      { wrapped: true, allowed: true, result: { mapped: 7 }, signal_id: 123 }
    end
    expect(runner.check_subtasks(**marked, result: { value: 42 })).to include(created: 0)
    expect(integration).not_to have_received(:attach_task)
    expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
  end

  it 'ignores late completion deliveries for unsuccessful terminal parents before evaluating a relationship' do
    parent = Legion::Data::Model::Task[fixture[:parent][:id]]
    statuses = Legion::Data::Model::Task::TERMINAL_STATUSES - %w[task.completed completed complete]
    statuses.each do |status|
      parent.update(status: status)
      expect(runner.check_subtasks(**options)).to include(subtasks: 0, created: 0)
    end
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
  end

  it 'rechecks a terminal status set during evaluation before creating a child or attaching a signal' do
    allow(integration).to receive(:evaluate_relationship) do
      Legion::Data::Model::Task[fixture[:parent][:id]].update(status: 'task.skipped')
      { wrapped: true, allowed: true, result: { mapped: 7 }, signal_id: 123 }
    end
    expect(runner.check_subtasks(**options)).to include(created: 0)
    expect(runner.check_subtasks(**options)).to include(created: 0, status: 'task.skipped')
    expect(integration).to have_received(:evaluate_relationship).once
    expect(integration).not_to have_received(:attach_task)
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id])).to be_empty
  end

  it 'keeps successful legacy completion redelivery idempotent' do
    receiver = bind_task_receiver(exchange: 'example')
    parent = Legion::Data::Model::Task[fixture[:parent][:id]]
    parent.update(status: 'complete')
    first = runner.check_subtasks(**options)
    parent.update(status: 'completed')
    expect(runner.check_subtasks(**options)).to include(created: 0, task_ids: first[:task_ids])
    expect(receiver.pop(timeout: 5)).to include(task_id: first[:task_ids].first)
    expect(receiver).to be_empty
    expect(integration).to have_received(:evaluate_relationship).once
  end

  it 'rechecks a rolled back cancellation on retry and dispatches the successful parent once' do
    receiver = bind_task_receiver(exchange: 'example')
    parent = Legion::Data::Model::Task[fixture[:parent][:id]]
    TASKER_SPEC_DB.transaction(savepoint: true, rollback: :always) do
      parent.update(status: 'task.cancelled', cancelled_at: Time.now)
      expect(runner.check_subtasks(**options)).to include(created: 0, status: 'task.cancelled')
      expect(integration).not_to have_received(:evaluate_relationship)
    end
    expect(parent.refresh[:status]).to eq('task.completed')
    expect(runner.check_subtasks(**options)).to include(created: 1)
    expect(runner.check_subtasks(**options)).to include(created: 0)
    expect(integration).to have_received(:evaluate_relationship).once
    expect(receiver.size).to eq(1)
  end

  it 'does not revive a skipped child when a rejected initial delivery is retried' do
    expect { runner.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected)
    child = Legion::Data::Model::Task.first(parent_id: fixture[:parent][:id])
    Legion::Extensions::Tasker::Runners::Updater.update_status(task_id: child.id, status: 'task.skipped', results: { valid: false })
    final = child.refresh.values.dup
    receiver = bind_task_receiver(exchange: 'example')
    expect(runner.check_subtasks(**options)).to include(created: 0, task_ids: [child.id])
    expect(delayed.fetch).to include(dispatched: 0)
    expect(child.refresh.values).to eq(final)
    expect(receiver).to be_empty
    expect(integration).to have_received(:evaluate_relationship).once
  end

  it 'keeps the ordinary conditions and transformation for an unwrapped relationship' do
    receiver = bind_task_receiver(exchange: 'task')
    source.update(tenant_id: nil)
    allow(integration).to receive(:evaluate_relationship).and_return(wrapped: false)
    expect(runner.check_subtasks(**options)).to include(created: 1)
    expect(Timeout.timeout(5) { receiver.pop }).to include(conditions: '{"all":[]}', transformation: '{"old":true}')
    expect(integration).not_to have_received(:attach_task)
  end

  it 'honors a stopped host handle even when a previous activation left the integration loaded' do
    receiver = bind_task_receiver(exchange: 'task')
    allow(Legion::Extensions).to receive(:dispatch_allowed_for_runner?).with('Legion::Extensions::Synapse::Runners::Evaluate').and_return(false)
    expect(runner.check_subtasks(**options)).to include(created: 1)
    expect(receiver.pop(timeout: 2)).to include(conditions: '{"all":[]}', transformation: '{"old":true}')
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(integration).not_to have_received(:attach_task)
  end

  it 'propagates an active but inconsistent store instead of sending an unverified fallback' do
    allow(integration).to receive(:available?).and_raise(Sequel::Error, 'wrong database')
    expect { runner.check_subtasks(**options) }.to raise_error(Sequel::Error, 'wrong database')
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(Legion::Data::Model::Task.where(parent_id: source.id)).to be_empty
  end

  it 'reuses children after delivery and after completion without recording another evaluation' do
    receiver = bind_task_receiver(exchange: 'example')
    result = runner.check_subtasks(**options)
    task = Legion::Data::Model::Task[result[:task_ids].first]
    expect(Timeout.timeout(5) { receiver.pop }).to include(task_id: task.id)
    expect(runner.check_subtasks(**options)).to include(created: 0, task_ids: [task.id])
    task.update(status: 'task.completed')
    expect(runner.check_subtasks(**options)).to include(created: 0, task_ids: [task.id])
    expect(integration).to have_received(:evaluate_relationship).once
    expect(integration).to have_received(:attach_task).once
    expect(receiver).to be_empty
  end

  it 'publishes and attaches only one child when two deliveries race after evaluation', :concurrent_dispatch do
    receiver = bind_task_receiver(exchange: 'example')
    input = options
    arrived = Queue.new
    release = Queue.new
    allow(integration).to receive(:evaluate_relationship) do |evaluation_key:, **|
      arrived << evaluation_key
      signal = release.pop(timeout: 5)
      raise 'concurrent dispatch stalled' unless signal

      { wrapped: true, allowed: true, signal_id: signal, result: { mapped: 7 } }
    end
    workers = Array.new(2) do
      Thread.new do
        Legion::Settings.with_overlay(data: { connected: true }, transport: { messages: { encrypt: false } }) do
          runner.check_subtasks(**input)
        end
      end
    end
    2.times { expect(arrived.pop(timeout: 5)).to eq(evaluation_key) }
    release << 123 << 124
    replies = workers.map(&:value)
    expect(replies.sum { |reply| reply[:created] }).to eq(1)
    expect(replies.map { |reply| reply[:task_ids] }.uniq.size).to eq(1)
    expect(integration).to have_received(:attach_task).once
    expect(receiver.pop(timeout: 5)).to include(task_id: replies.first[:task_ids].first)
    expect(receiver).to be_empty
  ensure
    release << 123 << 124
    workers.each(&:join)
    extension_id = fixture[:trigger].runner[:extension_id]
    Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id]).delete
    Legion::Data::Model::Task.where(id: fixture[:parent][:id]).delete
    fixture[:relationship].delete
    Legion::Data::Model::Function.where(id: [fixture[:trigger].id, fixture[:action].id]).delete
    Legion::Data::Model::Runner.where(extension_id: extension_id).delete
    Legion::Data::Model::Extension.where(id: extension_id).delete
  end

  it 'rejects non-Hash output before creating a child' do
    allow(integration).to receive(:evaluate_relationship).and_return(wrapped: true, allowed: true, result: 'invalid', signal_id: 123)
    expect { runner.check_subtasks(**options) }.to raise_error(ArgumentError, /Hash/)
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id])).to be_empty
  end

  it 'keeps missing-plugin work pending while delivering an unrelated CLI task once' do
    receiver = bind_task_receiver(exchange: 'example')
    fixture[:relationship].update(delay: 10)
    child = Legion::Data::Model::Task[runner.check_subtasks(**options)[:task_ids].first]
    expect(child[:status]).to eq('task.delayed')
    expect(runner.check_subtasks(**options)).to include(created: 0, task_ids: [child.id])
    expect(integration).to have_received(:attach_task).with(signal_id: 123, task_id: child.id, runner_class: 'Example::Target', function: 'consume').once
    expect(receiver).to be_empty
    cli = Legion::Data::Model::Task.create(function_id: fixture[:action].id, status: 'task.delayed', task_delay: 0,
                                           function_args: Legion::JSON.dump({ job: 'cli' }))
    hide_const('Legion::Extensions::Synapse::Integration')
    2.times { expect { delayed.fetch(now: child[:created] + 10) }.to raise_error(RuntimeError, /integration unavailable/) }
    expect(cli.refresh.status).to eq('task.queued')
    expect(receiver.pop(timeout: 2)).to include(task_id: cli.id, args: { job: 'cli' })
    expect(receiver).to be_empty
    expect(child.refresh[:status]).to eq('task.delayed')

    stub_const('Legion::Extensions::Synapse::Integration', integration)
    expect(delayed.fetch(now: child[:created] + 11)).to include(dispatched: 1)
    expect(integration).to have_received(:evaluate_relationship).once
    expect(integration).to have_received(:attach_task).with(signal_id: 123, task_id: child.id, runner_class: 'Example::Target', function: 'consume').twice
    expect(Timeout.timeout(5) { receiver.pop }).to include(args: { mapped: 7 }, task_id: child.id)
    expect(receiver).to be_empty
  end

  it 'keeps an existing signal pending through a role change and still delivers the next independent job' do
    receiver = bind_task_receiver(exchange: 'example')
    fixture[:relationship].update(delay: 10)
    child = Legion::Data::Model::Task[runner.check_subtasks(**options)[:task_ids].first]
    cli = Legion::Data::Model::Task.create(function_id: fixture[:action].id, status: 'task.delayed', task_delay: 0,
                                           function_args: Legion::JSON.dump({ job: 'cli' }))
    allow(integration).to receive(:available?).and_return(false)
    expect { delayed.fetch(now: child.created + 10) }.to raise_error(Legion::Extensions::Tasker::Helpers::TaskFinder::SynapseUnavailable)
    expect(receiver.pop(timeout: 2)).to include(task_id: cli.id)
    expect(child.refresh.status).to eq('task.delayed')
    expect(integration).to have_received(:attach_task).once
    allow(integration).to receive(:available?).and_return(true)
    expect(delayed.fetch(now: child.created + 11)).to include(dispatched: 1)
    expect(receiver.pop(timeout: 2)).to include(task_id: child.id, args: { mapped: 7 })
    expect(receiver).to be_empty
  end

  it 'reports a failed attachment and preserves the same child for retry' do
    receiver = bind_task_receiver(exchange: 'example')
    allow(integration).to receive(:attach_task).and_raise(Sequel::DatabaseError, 'unavailable')
    expect { runner.check_subtasks(**options) }.to raise_error(Sequel::DatabaseError, 'unavailable')
    expect(receiver).to be_empty
    child = Legion::Data::Model::Task.first(parent_id: fixture[:parent][:id])
    expect(child[:status]).to eq('task.delayed')
    allow(integration).to receive(:attach_task).and_return(success: true)
    expect(runner.check_subtasks(**options)).to include(created: 0, task_ids: [child.id])
    expect(Timeout.timeout(5) { receiver.pop }).to include(task_id: child.id)
    expect(integration).to have_received(:evaluate_relationship).once
  end

  it 'retries an unroutable immediate publication with the same child and signal' do
    expect { runner.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected)
    child = Legion::Data::Model::Task.first(parent_id: fixture[:parent][:id])
    expect(child[:status]).to eq('task.delayed')
    receiver = bind_task_receiver(exchange: 'example')
    expect(delayed.fetch(now: child[:created] + 1)).to include(dispatched: 1)
    expect(Timeout.timeout(5) { receiver.pop }).to include(task_id: child.id)
    expect(runner.check_subtasks(**options)).to include(created: 0, task_ids: [child.id])
    expect(receiver).to be_empty
    expect(integration).to have_received(:evaluate_relationship).once
    expect(integration).to have_received(:attach_task).with(signal_id: 123, task_id: child.id, runner_class: 'Example::Target', function: 'consume').twice
  end

  it 'retains the exact correlation when a delayed child expires without delivery' do
    fixture[:relationship].update(delay: 60)
    result = runner.check_subtasks(**options, deadline_at: (Time.now + 10).iso8601)
    child = Legion::Data::Model::Task[result[:task_ids].first]
    expect(delayed.fetch(now: child[:created] + 60)).to include(expired: 1, dispatched: 0)
    expect(child.refresh[:status]).to eq('task.expired')
    expect(integration).to have_received(:attach_task).with(signal_id: 123, task_id: child.id, runner_class: 'Example::Target', function: 'consume').once
  end

  it 'links a delayed child before cancellation without publishing it or creating a replacement' do
    receiver = bind_task_receiver(exchange: 'example')
    fixture[:relationship].update(delay: 60)
    child = Legion::Data::Model::Task[runner.check_subtasks(**options)[:task_ids].first]
    child.update(cancelled_at: Time.now)
    expect(delayed.fetch).to include(cancelled: 1, dispatched: 0)
    expect(runner.check_subtasks(**options)).to include(created: 0, task_ids: [child.id])
    expect(child.refresh[:status]).to eq('task.cancelled')
    expect(integration).to have_received(:attach_task).with(signal_id: 123, task_id: child.id, runner_class: 'Example::Target', function: 'consume').once
    expect(integration).to have_received(:evaluate_relationship).once
    expect(receiver).to be_empty
  end

  it 'rolls back the delayed insert if its signal cannot be attached' do
    fixture[:relationship].update(delay: 10)
    allow(integration).to receive(:attach_task).and_raise(Sequel::Error, 'conflicting signal')
    expect { runner.check_subtasks(**options) }.to raise_error(Sequel::Error, 'conflicting signal')
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id])).to be_empty
    allow(integration).to receive(:attach_task).and_return(success: true)
    expect(runner.check_subtasks(**options)).to include(created: 1)
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id], status: 'task.delayed').count).to eq(1)
  end

  it 'attaches a delayed poll even without a tracked parent' do
    fixture[:relationship].update(delay: 10)
    child = Legion::Data::Model::Task[runner.check_subtasks(**options.except(:task_id))[:task_ids].first]
    expect(child.values).to include(status: 'task.delayed', parent_id: nil)
    expect(integration).to have_received(:attach_task).with(signal_id: 123, task_id: child.id, runner_class: 'Example::Target', function: 'consume').once
  end

  it 'retains a delayed child and its exact signal when publication is rejected and retried' do
    fixture[:relationship].update(delay: 10)
    child = Legion::Data::Model::Task[runner.check_subtasks(**options)[:task_ids].first]
    expect { delayed.fetch(now: child[:created] + 10) }.to raise_error(Legion::Transport::PublishRejected)
    expect(child.refresh[:status]).to eq('task.delayed')
    receiver = bind_task_receiver(exchange: 'example')
    expect(delayed.fetch(now: child[:created] + 11)).to include(dispatched: 1)
    expect(Timeout.timeout(5) { receiver.pop }).to include(task_id: child.id)
    expect(integration).to have_received(:evaluate_relationship).once
    expect(integration).to have_received(:attach_task).with(signal_id: 123, task_id: child.id, runner_class: 'Example::Target',
                                                            function: 'consume').exactly(3).times
  end
end

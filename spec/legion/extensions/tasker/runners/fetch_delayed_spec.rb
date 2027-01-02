# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/runners/check_subtask'
require 'legion/extensions/tasker/runners/fetch_delayed'
require 'legion/extensions/tasker/transport/exchanges/tasker'

RSpec.describe Legion::Extensions::Tasker::Runners::FetchDelayed do
  subject(:runner) { described_class }
  let(:creator) { Legion::Extensions::Tasker::Runners::CheckSubtask }
  let(:wakeup) { Legion::Extensions::Tasker::Transport::Messages::FetchDelayed }

  it 'skips idle wakeups, including a future backlog, and sends only when the first job is due' do
    receiver = bind_task_receiver(exchange: 'task', tenant_id: nil)
    expect(runner.push).to include(requested: false)
    fixture = seed_relationship(delay: 600)
    child = Legion::Data::Model::Task[creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].first]
    expect(runner.push(now: child[:created] + 599)).to include(requested: false)
    expect(receiver).to be_empty
    expect(runner.push(now: child[:created] + 600)).to include(requested: true)
    expect(Timeout.timeout(5) { receiver.pop }).to be_a(Hash)
  end

  it 'does not query a disconnected database or publish a wakeup' do
    expect(Legion::Data::Model::Task).not_to receive(:where)
    expect(wakeup).not_to receive(:new)
    Legion::Settings.with_overlay(data: { connected: false }) do
      expect(runner.push).to include(requested: false, reason: :data_unavailable)
    end
  end

  it 'propagates real transport errors from wakeups when work is due' do
    fixture = seed_relationship(delay: 1)
    child = Legion::Data::Model::Task[creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].first]
    @tasker_queues.each(&:delete)
    @tasker_queues.clear
    expect { runner.push(now: child[:created] + 2) }.to raise_error(Legion::Transport::PublishRejected)
    expect(child.refresh[:status]).to eq('task.delayed')
  end

  before do
    @received = bind_task_receiver(exchange: 'example')
    @staged = bind_task_receiver(exchange: 'task')
  end

  it 'dispatches a delayed CLI row without a relationship or payload only when due' do
    fixture = seed_relationship
    task = Legion::Data::Model::Task.create(function_id: fixture[:action].id, status: 'task.delayed',
                                            function_args: Legion::JSON.dump({ message: 'later' }), task_delay: 30)
    received = bind_task_receiver(exchange: 'example', tenant_id: nil)
    expect(runner.fetch(now: task[:created] + 29)).to include(dispatched: 0)
    expect(runner.fetch(now: task[:created] + 30)).to include(dispatched: 1)
    expect(Timeout.timeout(5) { received.pop }).to include(task_id: task.id, args: { message: 'later' })
    expect(task.refresh[:status]).to eq('task.queued')
  end

  it 'does not dispatch a function made local-only while waiting' do
    fixture = seed_relationship(delay: 20)
    task = Legion::Data::Model::Task[creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].first]
    fixture[:action].update(remote_invocable: false)
    expect(runner.fetch(now: task[:created] + 20)).to include(dispatched: 0)
    expect(task.refresh[:status]).to eq('task.blocked')
    expect(@received).to be_empty
  end

  { 'cancelled' => 'task.cancelled', 'expired' => 'task.expired' }.each do |status, expected|
    it "does not publish a child of a legacy #{status} parent" do
      fixture = seed_relationship(delay: 1)
      child_id = creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].last
      child = Legion::Data::Model::Task[child_id]
      Legion::Data::Model::Task[fixture[:parent][:id]].update(status: status)

      expect(runner.fetch(now: child[:created] + 2)).to include(dispatched: 0)
      expect(child.refresh[:status]).to eq(expected)
      expect(@received).to be_empty
      expect(@staged).to be_empty
    end
  end

  it 'replays the stored immediate envelope after delay, even if the relationship changes' do
    fixture = seed_relationship(conditions: '{"all":[]}', transformation: '{"ok":true}', engine: 'erb')
    options = completion_options(fixture: fixture)
    creator.check_subtasks(**options)
    immediate = Timeout.timeout(5) { @staged.pop }
    fixture[:relationship].update(delay: 30)
    another = Legion::Data::Model::Task.create(function_id: fixture[:trigger].id, status: 'task.completed').values
    delayed = creator.check_subtasks(**options, task_id: another[:id])
    child = Legion::Data::Model::Task[delayed[:task_ids].first]
    expect(child[:status]).to eq('task.delayed')
    expect(runner.fetch(now: child[:created] + 29)).to include(dispatched: 0)

    fixture[:relationship].update(conditions: nil, transformation: nil, engine: nil, delay: 600)
    expect(runner.fetch(now: child[:created] + 30)).to include(dispatched: 1)
    expect(runner.fetch(now: child[:created] + 31)).to include(dispatched: 0)
    stored = Timeout.timeout(5) { @staged.pop }
    expect(stored.except(:task_id, :parent_id, :master_id, :message_id, :created_at))
      .to eq(immediate.except(:task_id, :parent_id, :master_id, :message_id, :created_at))
    expect(child.refresh[:status]).to eq('conditioner.queued')
  end

  it 'propagates parent cancellation without cancelling the next parentless task' do
    fixture = seed_relationship(delay: 60)
    result = creator.check_subtasks(**completion_options(fixture: fixture))
    child = Legion::Data::Model::Task[result[:task_ids].first]
    independent = Legion::Data::Model::Task.create(status: 'task.delayed', function_id: child[:function_id],
                                                   task_delay: 0, tenant_id: 'tenant', function_args: child[:function_args])
    Legion::Data::Model::Task[fixture[:parent][:id]].update(cancelled_at: Time.now)
    expect(runner.fetch).to include(cancelled: 1, dispatched: 1)
    expect(Legion::Data::Model::Task[result[:task_ids].first][:status]).to eq('task.cancelled')
    expect(independent.refresh[:status]).to eq('task.queued')
  end

  it 'does not let an older long-delay task consume the eligible dispatch batch' do
    fixture = seed_relationship(delay: 3600)
    options = completion_options(fixture: fixture)
    waiting = creator.check_subtasks(**options)[:task_ids].first
    fixture[:relationship].update(delay: 1)
    another = Legion::Data::Model::Task.create(status: 'task.completed').values
    due = creator.check_subtasks(**options, task_id: another[:id])[:task_ids].first
    Legion::Settings.with_overlay(extensions: { tasker: { delayed_batch_size: 1 } }) do
      expect(runner.fetch(now: Time.now + 2)).to include(dispatched: 1)
    end
    expect(Timeout.timeout(5) { @received.pop }[:task_id]).to eq(due)
    expect(Legion::Data::Model::Task[waiting][:status]).to eq('task.delayed')
  end

  it 'loads only due envelopes and reads parent status without one query per future child' do
    fixture = seed_relationship(delay: 3600)
    future = completion_options(fixture: fixture, results: Array.new(24) { |index| { index: index } })
    creator.check_subtasks(**future)
    fixture[:relationship].update(delay: 1)
    parent = Legion::Data::Model::Task.create(status: 'task.completed')
    due = creator.check_subtasks(**completion_options(fixture: fixture, task_id: parent.id))[:task_ids].first

    expect(Legion::Data::Model::Task).not_to receive(:[])
    expect(runner).to receive(:tasker_stored_payload).once.and_call_original
    expect(runner.fetch(now: Time.now + 2)).to include(dispatched: 1)
    expect(Timeout.timeout(5) { @received.pop }).to include(task_id: due)
    expect(Legion::Data::Model::Task.where(status: 'task.delayed').count).to eq(24)
  end

  it 'wakes for cancellations and expired parents even before a child is due' do
    fixture = seed_relationship(delay: 3600)
    child = Legion::Data::Model::Task[creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].first]
    other = Legion::Data::Model::Task.create(status: 'task.completed')
    another = Legion::Data::Model::Task[creator.check_subtasks(**completion_options(fixture: fixture, task_id: other.id))[:task_ids].first]
    child.update(cancelled_at: Time.now)
    other.update(status: 'timed_out')
    bind_task_receiver(exchange: 'task', tenant_id: nil)
    expect(runner.push).to include(requested: true)
    expect(runner.fetch).to include(dispatched: 0, expired: 1, cancelled: 1)
    expect(child.refresh[:status]).to eq('task.cancelled')
    expect(another.refresh[:status]).to eq('task.expired')
    expect(@received).to be_empty
    expect(runner.push).to include(requested: false)
  end

  it 'does not overwrite a destination completed before publication returns' do
    fixture = seed_relationship(delay: 1)
    child_id = creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].first
    child = Legion::Data::Model::Task[child_id]
    exchange = Legion::Transport::Exchange.declaration(name: 'example', tenant_id: 'tenant')
    queue = Legion::Transport::Connection.channel.queue_declare_without_recording_topology("completed-#{SecureRandom.uuid}")
    @tasker_queues << queue
    queue.bind(exchange[:name], routing_key: '#')
    queue.subscribe(manual_ack: false) do |_delivery, _properties, body|
      message = Legion::JSON.load(body)
      Legion::Data::Model::Task[message[:task_id]].update(status: 'task.completed')
    end

    expect(runner.fetch(now: child[:created] + 2)).to include(dispatched: 1)
    expect(child.refresh[:status]).to eq('task.completed')
  end

  it 'leaves a rejected publication delayed and publishes it after its route is restored' do
    fixture = seed_relationship(delay: 1)
    result = creator.check_subtasks(**completion_options(fixture: fixture))
    child = Legion::Data::Model::Task[result[:task_ids].first]
    @tasker_queues.each(&:delete)
    @tasker_queues.clear

    expect { runner.fetch(now: child[:created] + 2) }.to raise_error(Legion::Transport::PublishRejected)
    expect(child.refresh[:status]).to eq('task.delayed')
    received = bind_task_receiver(exchange: 'example')
    expect(runner.fetch(now: child[:created] + 2)).to include(dispatched: 1)
    expect(Timeout.timeout(5) { received.pop }[:task_id]).to eq(child.id)
    expect(child.refresh[:status]).to eq('task.queued')
  end

  it 'keeps a missing target binding visible without starving the next due queue' do
    fixture = seed_relationship(delay: 1)
    child = Legion::Data::Model::Task[creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].first]
    fixture[:relationship].update(conditions: '{"all":[]}')
    other = Legion::Data::Model::Task.create(function_id: fixture[:trigger].id, status: 'task.completed')
    due = creator.check_subtasks(**completion_options(fixture: fixture, task_id: other.id))[:task_ids].first
    @tasker_queues.shift.delete
    expect { runner.fetch(now: Time.now + 2) }.to raise_error(Legion::Transport::PublishRejected)
    expect(child.refresh[:status]).to eq('task.delayed')
    expect(Timeout.timeout(5) { @staged.pop }).to include(task_id: due)
  end

  it 'reports an unsupported relationship without changing its original child or stopping independent due work' do
    fixture = seed_relationship(delay: 1)
    child = Legion::Data::Model::Task[creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].first]
    fixture[:relationship].update(relationship_type: 'unsupported-example')
    original = child.values.dup
    independent = Legion::Data::Model::Task.create(function_id: fixture[:action].id, status: 'task.delayed', task_delay: 0,
                                                   function_args: Legion::JSON.dump({ independent: true }))
    received = bind_task_receiver(exchange: 'example', tenant_id: nil)
    expect(runner.fetch(now: child[:created] + 2)).to include(success: false, status: 'task.blocked',
                                                              reason: :unsupported_relationship_type, relationship_id: fixture[:relationship].id,
                                                              task_id: child.id, dispatched: 1)
    expect(child.refresh.values).to eq(original)
    expect(received.pop(timeout: 1)).to include(task_id: independent.id, args: { independent: true })
    expect(@received.pop(timeout: 1)).to include(task_id: independent.id)
    expect(@received).to be_empty
    expect(@staged).to be_empty
  end

  it 'retains an unsupported saved type even if the current relationship is ordinary' do
    fixture = seed_relationship(delay: 1)
    child = Legion::Data::Model::Task[creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].first]
    dispatch = Legion::JSON.load(child[:payload]).merge(relationship_type: 'unsupported-example')
    child.update(payload: Legion::JSON.dump(dispatch))
    original = child.values.dup
    expect(runner.fetch(now: child[:created] + 2)).to include(status: 'task.blocked', reason: :unsupported_relationship_type)
    expect(child.refresh.values).to eq(original)
    expect(@received).to be_empty
  end

  it 'holds unrecognized envelope controls while preserving opaque business input' do
    fixture = seed_relationship(delay: 1, options: '{}')
    input = completion_options(fixture: fixture, result: { owner_hint: { label: 'retained' } })
    child = Legion::Data::Model::Task[creator.check_subtasks(**input)[:task_ids].first]
    dispatch = Legion::JSON.load(child[:payload])
    [dispatch.merge(review_recovery: true), dispatch.merge(options: dispatch[:options].merge(synapse_signal_id: 42)),
     dispatch.merge(unknown_control: false)].each do |unsupported|
      child.update(payload: Legion::JSON.dump(unsupported))
      original = child.values.dup
      expect(runner.fetch(now: child[:created] + 2)).to include(dispatched: 0, reason: :unsupported_relationship_type, task_id: child.id)
      expect(child.refresh.values).to eq(original)
      expect(@received).to be_empty
    end
    child.update(payload: Legion::JSON.dump(dispatch))
    fixture[:relationship].update(active: false)
    expect(runner.fetch(now: child[:created] + 2)).to include(dispatched: 0, reason: :chain_binding_mismatch)
    fixture[:relationship].update(active: true)
    expect(runner.fetch(now: child[:created] + 2)).to include(dispatched: 1)
    expect(@received.pop(timeout: 1)).to include(task_id: child.id, args: input[:result])
  end

  %i[function_id runner_class function].each do |field|
    it "rejects an actual conflicting stored #{field} before claiming or publishing the child" do
      fixture = seed_relationship(delay: 1)
      child = Legion::Data::Model::Task[creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].first]
      dispatch = Legion::JSON.load(child[:payload])
      dispatch[:options][field] = field == :function_id ? -1 : 'Unregistered'
      child.update(payload: Legion::JSON.dump(dispatch))
      original = child.values.dup
      expect { runner.fetch(now: child[:created] + 2) }.to raise_error(ArgumentError, /conflicting target/)
      expect(child.refresh.values).to eq(original)
      expect(@received).to be_empty
      expect(@staged).to be_empty
    end
  end

  it 'allows only one native publisher to claim the same existing delayed row' do
    fixture = seed_relationship(delay: 1)
    child = Legion::Data::Model::Task[creator.check_subtasks(**completion_options(fixture: fixture))[:task_ids].first]
    ready = Queue.new
    start = Queue.new
    workers = Array.new(2) do
      Thread.new do
        ready << true
        start.pop
        runner.fetch(now: child[:created] + 2)
      end
    end
    2.times { ready.pop }
    2.times { start << true }
    receipts = workers.map(&:value)
    expect(receipts.sum { |receipt| receipt.fetch(:dispatched) }).to eq(1)
    expect(@received.pop(timeout: 1)).to include(task_id: child.id)
    expect(@received).to be_empty
    expect(child.refresh[:status]).to eq('task.queued')
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id]).count).to eq(1)
  end
end

# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/actors/fetch_delayed_push'
require 'legion/extensions/tasker/runners/fetch_delayed'

RSpec.describe Legion::Extensions::Tasker::Helpers::TechnicalRecovery do
  let(:fixture) { seed_relationship(name: 'github.technical.eval', relationship_type: 'technical_canary', created: now - 900) }
  let(:link) { fixture[:relationship] }
  let(:source) { fixture[:trigger] }
  let(:action) { fixture[:action] }
  let(:now) { Time.now }
  let(:repository) { 'example/core' }
  let(:payload) { { repository: repository } }
  let(:wrapper) { double('RelationshipWrapper') }
  let(:integration) { double('SynapseIntegration') }
  let(:receiver) { bind_task_receiver(exchange: 'example', tenant_id: nil) }

  before do
    TASKER_SPEC_DB.create_table(:schedules) do
      primary_key :id
      String :name
      Integer :function_id
      TrueClass :active
      Integer :definition_version
      String :payload
      String :context
    end
    TASKER_SPEC_DB.create_table(:schedule_occurrences) do
      primary_key :id
      Integer :schedule_id
      Integer :task_id
      String :status
      DateTime :completed_at
    end
    stub_const('Legion::Extensions::Scheduler::Data::Model::Schedule', Class.new(Sequel::Model(:schedules)))
    stub_const('Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence', Class.new(Sequel::Model(:schedule_occurrences)))
    stub_const('Legion::Extensions::Synapse::Helpers::TechnicalCanary::SOURCE', 'Example::Source')
    stub_const('Legion::Extensions::Synapse::Helpers::TechnicalCanary::TARGET', 'Example::Target')
    stub_const('Legion::Extensions::Synapse::Helpers::RelationshipWrapper', wrapper)
    stub_const('Legion::Extensions::Synapse::Integration', integration)
    source.update(name: 'collect')
    allow(wrapper).to receive(:status).with(relationship_id: link.id)
                                      .and_return(success: true, enrolled: true, source_function_id: source.id, target_function_id: action.id)
    allow(integration).to receive(:evaluate_relationship) do |payload:, **|
      { wrapped: true, allowed: true, result: payload, signal_id: payload[:events].first[:number] }
    end
    allow(integration).to receive(:attach_task).and_return(success: true)
    receiver
  end

  def schedule
    @schedule ||= Legion::Extensions::Scheduler::Data::Model::Schedule.create(
      function_id: source.id, active: true, definition_version: 1, name: "#{link.name}/#{repository}",
      payload: Legion::JSON.dump(payload), context: Legion::JSON.dump({})
    )
  end

  def completed_poll(age: 120, **changes)
    slot = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.create(
      schedule_id: schedule.id, completed_at: now - age, status: 'task.completed'
    )
    envelope = {
      function_id: source.id, runner_class: 'Example::Source', function: 'collect', args: payload,
      schedule_id: schedule.id, occurrence_id: slot.id, definition_version: schedule.definition_version
    }
    event = { success: true, repository: repository, events: [{ number: slot.id }] }
    task = Legion::Data::Model::Task.create(
      function_id: source.id, status: 'task.completed', payload: Legion::JSON.dump(envelope), created: now - age,
      results: Legion::JSON.dump(event), function_args: Legion::JSON.dump(payload), **changes
    )
    slot.update(task_id: task.id)
    task
  end

  it 'uses the original scoped receipt and does not repeat a completed handoff' do
    task = completed_poll
    2.times { described_class.new.poll(now: now) }
    expect(receiver.pop(timeout: 1)).to include(parent_id: task.id, master_id: task.id, args: Legion::JSON.load(task.results))
    expect(receiver).to be_empty
    expect(integration).to have_received(:evaluate_relationship).once.with(hash_including(evaluation_key: "task:#{task.id}:relationship:#{link.id}:child:0"))
    expect(integration).to have_received(:attach_task).once
    expect(Legion::Data::Model::Task.where(parent_id: task.id).count).to eq(1)
  end

  context 'when shutdown overlaps a recovery page' do
    let(:client) { Legion::Settings[:client].merge(shutting_down: false) }
    let(:actor) { Legion::Extensions::Tasker::Actor::FetchDelayedPush.allocate }
    let(:worker) { actor.args.fetch(:technical_recovery) }

    before do
      client
      allow(Legion::Settings).to receive(:[]).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:client).and_return(client)
    end

    it 'rolls back an interrupted attachment, names its parent and resumes once from the same signal' do
      task = completed_poll
      allow(integration).to receive(:available?) { !client[:shutting_down] }
      allow(worker).to receive(:tasker_attach_synapse).and_wrap_original do |attach, **args|
        client[:shutting_down] = true
        attach.call(**args)
      end

      expect(actor.runner_class.push(**actor.args)).to include(success: false, status: :deferred, reason: :shutting_down, parent_id: task.id, requested: false)
      expect(Legion::Data::Model::Task.where(parent_id: task.id)).to be_empty
      expect(integration).not_to have_received(:attach_task)
      expect(receiver).to be_empty

      client[:shutting_down] = false
      2.times { described_class.new.poll(now: now) }
      child = Legion::Data::Model::Task.first(parent_id: task.id)
      expect(integration).to have_received(:attach_task).once.with(hash_including(signal_id: Legion::JSON.load(task.results)[:events].first[:number],
                                                                                  task_id:   child.id))
      expect(receiver.pop(timeout: 1)).to include(task_id: child.id, parent_id: task.id)
      expect(receiver).to be_empty
    end

    it 'stops before the next parent without advancing past an unfinished page' do
      first = completed_poll
      completed_poll
      allow(worker).to receive(:candidates).and_wrap_original do |fetch, **args|
        fetch.call(**args).tap { client[:shutting_down] = true }
      end
      Legion::Settings.with_overlay(extensions: { tasker: { technical_recovery: { batch_size: 1 } } }) do
        expect(worker.poll(clock: 1, now: now)).to include(status: :deferred, parent_id: first.id)
        expect(integration).not_to have_received(:evaluate_relationship)
        client[:shutting_down] = false
        allow(worker).to receive(:candidates).and_call_original
        worker.poll(clock: 61, now: now)
        expect(receiver.pop(timeout: 1)).to include(parent_id: first.id)
        expect(receiver).to be_empty
      end
    end

    it 'keeps an unexpected unavailable integration visible outside shutdown' do
      task = completed_poll
      error = Legion::Extensions::Tasker::Helpers::TaskFinder::SynapseUnavailable.new('unavailable')
      allow(integration).to receive(:attach_task).and_raise(error)
      expect { worker.poll(now: now) }.to(raise_error { |raised| expect(raised).to equal(error) })
      expect(Legion::Data::Model::Task.where(parent_id: task.id)).to be_empty
      expect(receiver).to be_empty
    end

    it 'never converts an ambiguous publication to a retryable shutdown deferral' do
      task = completed_poll
      allow(Legion::Transport::Publisher).to receive(:publish) do
        client[:shutting_down] = true
        { accepted: false, status: :confirm_timeout }
      end
      expect { worker.poll(now: now) }.to raise_error(Legion::Transport::PublishRejected)
      expect(Legion::Data::Model::Task.first(parent_id: task.id).status).to eq('task.queued')
      client[:shutting_down] = false
      described_class.new.poll(now: now + 60)
      expect(Legion::Transport::Publisher).to have_received(:publish).once
    end
  end

  it 'does not revisit terminal or ambiguous queued children, other tenants, quiet polls or stale schedules' do
    completed_poll(age: 10)
    completed_poll(age: 90_000)
    completed_poll(tenant_id: 'other')
    completed_poll(cancelled_at: now)
    completed_poll(status: 'task.skipped')
    completed_poll(results: nil)
    completed_poll(payload: nil)
    completed_poll(function_args: '{"repository":"elsewhere"}')
    %w[task.completed task.queued task.failed task.skipped task.cancelled task.unknown].each do |status|
      task = completed_poll
      Legion::Data::Model::Task.create(parent_id: task.id, function_id: action.id, relationship_id: link.id, status: status)
    end
    described_class.new.poll(now: now)
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(receiver).to be_empty
  end

  it 'honors current enrollment and does not fan out through any other relationship' do
    task = completed_poll
    Legion::Data::Model::Relationship.create(trigger_id: source.id, action_id: action.id, allow_new_chains: true)
    schedule.update(active: false)
    described_class.new.poll(now: now)
    schedule.update(active: true)
    link.update(active: false)
    described_class.new.poll(now: now)
    expect(receiver).to be_empty
    link.update(active: true)
    described_class.new.poll(now: now)
    expect(receiver.pop(timeout: 1)).to include(relationship_id: link.id, parent_id: task.id)
    expect(receiver).to be_empty
  end

  it 'advances past an invalid receipt and bounds every page' do
    completed_poll(results: '{')
    first = completed_poll
    second = completed_poll
    Legion::Settings.with_overlay(extensions: { tasker: { technical_recovery: { batch_size: 1 } } }) do
      worker = described_class.new
      worker.poll(clock: 1, now: now)
      expect(receiver).to be_empty
      worker.poll(clock: 61, now: now)
      expect(receiver.pop(timeout: 1)).to include(parent_id: first.id)
      expect(receiver).to be_empty
      worker.poll(clock: 121, now: now)
      expect(receiver.pop(timeout: 1)).to include(parent_id: second.id)
    end
  end

  it 'skips recovery while either peer is excluded from the running host' do
    task = completed_poll
    worker = described_class.new
    allow(Legion::Extensions).to receive(:dispatch_allowed_for_runner?).with('Legion::Extensions::Scheduler::Runners::Schedule').and_return(false)
    worker.poll(now: now)
    allow(Legion::Extensions).to receive(:dispatch_allowed_for_runner?).with('Legion::Extensions::Scheduler::Runners::Schedule').and_return(true)
    allow(integration).to receive(:available?).and_return(false)
    worker.poll(now: now)
    expect(wrapper).not_to have_received(:status)
    expect(receiver).to be_empty

    allow(integration).to receive(:available?).and_return(true)
    worker.poll(now: now)
    expect(receiver.pop(timeout: 2)).to include(parent_id: task.id)
    expect(receiver).to be_empty
  end

  it 'retries a rejected technical publication from the reserved child, preserving its signal' do
    task = completed_poll
    @tasker_queues.first.unbind('example', routing_key: '#')
    expect { described_class.new.poll(now: now) }.to raise_error(Legion::Transport::PublishRejected)
    child = Legion::Data::Model::Task.first(parent_id: task.id)
    expect(child.status).to eq('task.dispatching')
    @tasker_queues.first.bind('example', routing_key: '#')
    described_class.new.poll(now: now + 60)
    expect(receiver.pop(timeout: 1)).to include(task_id: child.id)
    expect(child.refresh.status).to eq('task.queued')
    expect(integration).to have_received(:evaluate_relationship).once
    expect(receiver).to be_empty
  end

  it 'does not send the same child again when the message arrived but its confirmation timed out' do
    task = completed_poll
    allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |publish, **args|
      publish.call(**args).merge(accepted: false, status: :confirm_timeout)
    end
    expect { described_class.new.poll(now: now) }.to raise_error(Legion::Transport::PublishRejected, /confirm_timeout/)
    child = Legion::Data::Model::Task.first(parent_id: task.id)
    expect(receiver.pop(timeout: 1)).to include(task_id: child.id, parent_id: task.id)
    described_class.new.poll(now: now + 60)
    expect(child.refresh.status).to eq('task.queued')
    expect(Legion::Transport::Publisher).to have_received(:publish).once
    expect(integration).to have_received(:attach_task).once
    expect(receiver).to be_empty
  end

  it 'keeps the original claim when publication is interrupted after delivery' do
    task = completed_poll
    allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |publish, **args|
      publish.call(**args)
      raise 'interrupted before confirmation'
    end
    expect { described_class.new.poll(now: now) }.to raise_error(RuntimeError, 'interrupted before confirmation')
    child = Legion::Data::Model::Task.first(parent_id: task.id)
    expect(receiver.pop(timeout: 1)).to include(task_id: child.id, parent_id: task.id)
    expect(child.status).to eq('task.queued')
    described_class.new.poll(now: now + 60)
    expect(Legion::Transport::Publisher).to have_received(:publish).once
    expect(integration).to have_received(:attach_task).once
    expect(receiver).to be_empty
  end

  it 'does not duplicate an unkeyed child a legacy consumer created during evaluation' do
    task = completed_poll
    allow(integration).to receive(:evaluate_relationship) do |payload:, **|
      Legion::Data::Model::Task.create(parent_id: task.id, function_id: action.id, relationship_id: link.id, status: 'task.queued')
      { wrapped: true, allowed: true, result: payload, signal_id: 14 }
    end
    described_class.new.poll(now: now)
    expect(receiver).to be_empty
    expect(integration).not_to have_received(:attach_task)
    expect(Legion::Data::Model::Task.where(parent_id: task.id).count).to eq(1)
  end

  it 'ignores a reserved delivery if the stored destination no longer matches the registered route' do
    task = completed_poll
    @tasker_queues.first.unbind('example', routing_key: '#')
    expect { described_class.new.poll(now: now) }.to raise_error(Legion::Transport::PublishRejected)
    child = Legion::Data::Model::Task.first(parent_id: task.id)
    @tasker_queues.first.bind('example', routing_key: '#')
    dispatch = Legion::JSON.load(child.payload)
    dispatch[:options][:routing_key] = 'example.unknown.destination'
    child.update(payload: Legion::JSON.dump(dispatch))
    described_class.new.poll(now: now + 60)
    expect(child.refresh.status).to eq('task.dispatching')
    expect(receiver).to be_empty
  end

  it 'excludes polls completed before the latest activation and obsolete schedule versions' do
    completed_poll(age: 300)
    schedule.update(definition_version: 2)
    completed_poll(age: 500)
    link.update(updated: now - 400)
    valid = completed_poll
    described_class.new.poll(now: now)
    expect(receiver.pop(timeout: 1)).to include(parent_id: valid.id)
    expect(receiver).to be_empty
    expect(integration).to have_received(:evaluate_relationship).once
  end

  it 'uses the existing polling actor and skips an early wake' do
    task = completed_poll
    actor = Legion::Extensions::Tasker::Actor::FetchDelayedPush.allocate
    expect(actor.runner_class.push(**actor.args)).to include(success: true, requested: false)
    expect(receiver.pop(timeout: 1)).to include(parent_id: task.id)
    completed_poll
    expect(actor.runner_class.push(**actor.args)).to include(success: true, requested: false)
    expect(receiver).to be_empty
  end

  it 'validates the bounded recovery policy and permits an explicit opt out' do
    completed_poll
    Legion::Settings.with_overlay(extensions: { tasker: { technical_recovery: { enabled: false } } }) do
      described_class.new.poll(now: now)
    end
    %i[interval_seconds batch_size grace_seconds max_age_seconds].each do |key|
      Legion::Settings.with_overlay(extensions: { tasker: { technical_recovery: { key => 0 } } }) do
        expect { described_class.new.poll }.to raise_error(ArgumentError, /technical_recovery/)
      end
    end
    expect(receiver).to be_empty
  end
end

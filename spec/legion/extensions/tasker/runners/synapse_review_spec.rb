# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/runners/check_subtask'
require 'legion/extensions/tasker/runners/fetch_delayed'
require 'legion/extensions/tasker/runners/updater'
require 'legion/transport/messages/task_update'

RSpec.describe Legion::Extensions::Tasker::Runners::CheckSubtask, 'technical reviews' do
  let(:integration) { double('SynapseIntegration') }
  let(:fixture) { seed_relationship(name: 'gaia.workflow.review', relationship_type: 'synapse_review') }
  let(:relationship) { fixture[:relationship] }
  let(:parent) { Legion::Data::Model::Task[fixture[:parent][:id]] }
  let(:receiver) { bind_task_receiver(exchange: 'example') }
  let(:receipt) { { success: true, status: 'ready', initiative: { draft: 'personal draft' } } }
  let(:options) do
    completion_options(fixture: fixture, required_parent_status: 'task.completed',
                       result: receipt, original_args: { operation_id: 'local operation', text: 'owner text' })
  end

  around do |example|
    Legion::Settings.with_overlay(data: { tenant_id: 'tenant' }) { example.run }
  end

  before do
    parent.update(tenant_id: 'tenant', results: Legion::JSON.dump({ success: true, status: 'ready' }))
    fixture[:trigger].update(remote_invocable: false)
    stub_const('Legion::Extensions::Synapse::Integration', integration)
    allow(integration).to receive(:evaluate_relationship).and_return(wrapped: true, allowed: true, signal_id: 42,
                                                                     result: { status: 'ready' })
    allow(integration).to receive(:attach_task).and_return(success: true)
    receiver
  end

  it 'sends one status-only result with the recorded tenant and exact task lineage' do
    key = "task:#{parent.id}:relationship:#{relationship.id}:child:0"
    expect(integration).to receive(:evaluate_relationship).with(
      relationship_id: relationship.id, payload: { status: 'ready' }, original_args: {}, evaluation_key: key,
      review_task: { parent_id: parent.id, tenant_id: 'tenant' }
    ).once
    check = described_class.check_subtasks(**options)
    expect(check).to include(success: true, created: 1, subtasks: 1)
    task = Legion::Data::Model::Task[check[:task_ids].first]
    expect(task.values).to include(parent_id: parent.id, master_id: parent.id, function_id: fixture[:action].id,
                                   relationship_id: relationship.id, tenant_id: 'tenant', status: 'task.queued')
    expect(Legion::JSON.load(task[:function_args])).to eq(status: 'ready')
    stored = Legion::JSON.load(task[:payload]).fetch(:options)
    expect(stored).to include(synapse_signal_id: 42, trigger_function_id: fixture[:trigger].id)
    expect(integration).to have_received(:attach_task).once.with(signal_id: 42, task_id: task.id, runner_class: 'Example::Target', function: 'consume')
    delivered = receiver.pop(timeout: 2)
    expect(delivered).to include(args: { status: 'ready' }, results: { status: 'ready' }, task_id: task.id,
                                 parent_id: parent.id, tenant_id: 'tenant', relationship_id: relationship.id)
    expect(delivered).not_to have_key(:synapse_signal_id)
    [stored, delivered].each do |payload|
      expect(payload.keys & %i[function_args original_args schema engine_options]).to be_empty
      expect(Legion::JSON.dump(payload)).not_to include('personal draft', 'owner text', 'local operation')
    end
    expect(described_class.check_subtasks(**options)).to include(created: 0, task_ids: [task.id])
    expect(receiver).to be_empty
  end

  context 'with a review activation boundary' do
    let(:wrapper) { double('RelationshipWrapper') }
    let(:boundary) { Legion::JSON.dump({ after_task_id: parent.id }) }

    before do
      stub_const('Legion::Extensions::Synapse::Helpers::RelationshipWrapper', wrapper)
      allow(wrapper).to receive(:review_cutoff).with(options: boundary).and_return(parent.id)
    end

    it 'refuses a delayed completion at or before reactivation and accepts the next tracked job' do
      relationship.update(options: boundary)
      expect(described_class.check_subtasks(**options)).to include(created: 0, subtasks: 0)
      expect(integration).not_to have_received(:evaluate_relationship)
      current = Legion::Data::Model::Task.create(function_id: parent.function_id, tenant_id: parent.tenant_id, status: parent.status, results: parent.results)
      expect(described_class.check_subtasks(**options, task_id: current.id)).to include(created: 1)
      expect(receiver.pop(timeout: 2)).to include(parent_id: current.id)
      expect(receiver).to be_empty
    end

    it 'ignores malformed activation metadata without treating it as legacy' do
      relationship.update(options: 'bad')
      allow(wrapper).to receive(:review_cutoff).with(options: 'bad').and_return(nil)
      expect(described_class.check_subtasks(**options)).to include(created: 0)
      expect(integration).not_to have_received(:evaluate_relationship)
      expect(receiver).to be_empty
    end

    it 'rechecks reactivation between evaluation and child creation' do
      allow(integration).to receive(:evaluate_relationship) do
        relationship.update(options: boundary)
        { wrapped: true, allowed: true, signal_id: 42, result: { status: 'ready' } }
      end
      expect(described_class.check_subtasks(**options)).to include(created: 0)
      expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
      expect(receiver).to be_empty
    end

    it 'blocks a pending publication from an earlier activation interval' do
      @tasker_queues.first.unbind('example', routing_key: '#')
      expect { described_class.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected)
      child = Legion::Data::Model::Task.first(parent_id: parent.id)
      relationship.update(options: boundary)
      @tasker_queues.first.bind('example', routing_key: '#')
      expect(Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: child.created + 1)).to include(dispatched: 0)
      expect(child.refresh.status).to eq('task.blocked')
      expect(receiver).to be_empty
    end

    it 'allows unrelated CLI work while a pending review waits for its activation checker' do
      @tasker_queues.first.unbind('example', routing_key: '#')
      expect { described_class.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected)
      child = Legion::Data::Model::Task.first(parent_id: parent.id)
      previous = Legion::JSON.dump({ after_task_id: 0 })
      relationship.update(options: previous)
      allow(wrapper).to receive(:review_cutoff).with(options: previous).and_return(0)
      cli = Legion::Data::Model::Task.create(function_id: fixture[:action].id, status: 'task.delayed', task_delay: 0,
                                             function_args: Legion::JSON.dump({ job: 'cli' }))
      hide_const('Legion::Extensions::Synapse::Helpers::RelationshipWrapper')
      @tasker_queues.first.bind('example', routing_key: '#')
      worker = Legion::Extensions::Tasker::Runners::FetchDelayed
      2.times { expect { worker.fetch(now: child.created + 1) }.to raise_error(RuntimeError, /activation check unavailable/) }
      expect(child.refresh.status).to eq('task.dispatching')
      expect(cli.refresh.status).to eq('task.queued')
      expect(receiver.pop(timeout: 2)).to include(task_id: cli.id, args: { job: 'cli' })
      expect(receiver).to be_empty
      stub_const('Legion::Extensions::Synapse::Helpers::RelationshipWrapper', wrapper)
      expect(worker.fetch(now: child.created + 2)).to include(dispatched: 1)
      expect(worker.fetch(now: child.created + 3)).to include(dispatched: 0)
      expect(receiver.pop(timeout: 2)).to include(task_id: child.id, args: { status: 'ready' })
      expect(receiver).to be_empty
    end
  end

  it 'does not evaluate untracked, stale, private, unsuccessful or intermediate work' do
    denied = [
      options.except(:required_parent_status),
      options.except(:tenant_id),
      options.merge(gaia_private: true),
      options.merge(task_id: nil),
      options.merge(tenant_id: 'another'),
      options.merge(result: [receipt]),
      options.merge(result: receipt.merge(error: 'incomplete')),
      options.merge(result: receipt.merge(success: false)),
      options.merge(result: receipt.except(:success))
    ]
    %w[planned drafted prepared checked skipped].each { |stage| denied << options.merge(result: receipt.merge(status: stage)) }
    denied.each { |entry| expect(described_class.check_subtasks(**entry)).to include(created: 0, subtasks: 0) }
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
    expect(receiver).to be_empty
  end

  it 'treats a missing tenant as a distinct scope and rejects a substituted tenant' do
    parent.update(tenant_id: nil)
    expect(described_class.check_subtasks(**options)).to include(created: 0)
    expect(integration).not_to have_received(:evaluate_relationship)
    Legion::Settings.with_overlay(data: { tenant_id: nil }) do
      expect(described_class.check_subtasks(**options.except(:tenant_id))).to include(created: 1)
    end
    expect(Legion::Data::Model::Task.first(parent_id: parent.id)[:tenant_id]).to be_nil
  end

  it 'rejects a stale ready message for a successful parent without its exact stored receipt' do
    rows = [nil, '{bad', { success: true, status: 'planned' }, { success: true, status: 'drafted' },
            { success: false, status: 'ready' }, { success: true, status: 'ready', prompt: 'extra input' }]
    rows.each do |row|
      parent.update(results: row.is_a?(Hash) ? Legion::JSON.dump(row) : row)
      expect(described_class.check_subtasks(**options)).to include(created: 0, subtasks: 0)
    end
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(receiver).to be_empty
  end

  it 'waits for a separate worker status update and admits the committed receipt only once' do
    updates = bind_task_receiver(exchange: 'task')
    parent.update(status: 'task.running', results: nil)
    expect { described_class.check_subtasks(**options) }.to raise_error(RuntimeError, /awaiting completion/)
    expect(integration).not_to have_received(:evaluate_relationship)
    Legion::Transport::Messages::TaskUpdate.new(
      task_id: parent.id, status: 'task.completed', tenant_id: 'tenant', results: { success: true, status: 'ready' },
      runner_outcome: { runner_class: 'Example::Source', function: 'produce', gaia_private: false }
    ).publish!
    packet = updates.pop(timeout: 2)
    updater = Legion::Extensions::Tasker::Runners::Updater
    expect(updater.update_status(**packet)).to include(success: true, changed: true)
    expect(described_class.check_subtasks(**options)).to include(created: 1)
    expect(updater.update_status(**packet)).to include(changed: false)
    expect(described_class.check_subtasks(**options)).to include(created: 0)
    expect(integration).to have_received(:evaluate_relationship).once
    expect(receiver.size).to eq(1)
  end

  it 'never falls back to ordinary propagation without an admitted correlated signal' do
    [
      { wrapped: false }, { wrapped: true, allowed: false }, { wrapped: true, allowed: true, result: { status: 'ready' } },
      { wrapped: true, allowed: true, result: { status: 'drafted' }, signal_id: 42 }
    ].each do |reply|
      allow(integration).to receive(:evaluate_relationship).and_return(reply)
      expect(described_class.check_subtasks(**options)).to include(created: 0, subtasks: 0)
    end
    expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
    expect(receiver).to be_empty
  end

  it 'holds a rejected delivery for the ordinary delayed worker and reuses its signal' do
    @tasker_queues.first.unbind('example', routing_key: '#')
    expect { described_class.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected)
    child = Legion::Data::Model::Task.first(parent_id: parent.id)
    expect(child.values).to include(status: 'task.dispatching', task_delay: 0, tenant_id: 'tenant')
    expect(integration).to have_received(:attach_task).once
    expect(receiver).to be_empty
    @tasker_queues.first.bind('example', routing_key: '#')
    delayed = Legion::Extensions::Tasker::Runners::FetchDelayed
    expect(delayed.fetch(now: child[:created] + 1)).to include(dispatched: 1)
    expect(delayed.fetch(now: child[:created] + 2)).to include(dispatched: 0)
    expect(receiver.pop(timeout: 2)).to include(task_id: child.id, parent_id: parent.id, args: { status: 'ready' })
    expect(receiver).to be_empty
    expect(integration).to have_received(:evaluate_relationship).once
    expect(integration).to have_received(:attach_task).twice.with(signal_id: 42, task_id: child.id, runner_class: 'Example::Target', function: 'consume')
  end

  %i[parent_receipt relationship extra_results missing_signal].each do |change|
    it "blocks a stale review before delayed delivery after #{change}" do
      @tasker_queues.first.unbind('example', routing_key: '#')
      expect { described_class.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected)
      child = Legion::Data::Model::Task.first(parent_id: parent.id)
      case change
      when :parent_receipt then parent.update(results: Legion::JSON.dump({ success: true, status: 'planned' }))
      when :relationship then relationship.update(active: false)
      else
        payload = Legion::JSON.load(child.payload)
        payload[:options][:results][:text] = 'owner text' if change == :extra_results
        payload[:options].delete(:synapse_signal_id) if change == :missing_signal
        child.update(payload: Legion::JSON.dump(payload))
      end
      @tasker_queues.first.bind('example', routing_key: '#')
      expect(Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: child[:created] + 1)).to include(dispatched: 0)
      expect(child.refresh.status).to eq('task.blocked')
      expect(integration).to have_received(:attach_task).once
      expect(receiver).to be_empty
    end
  end

  it 'does not dispatch or create an ordinary child when Synapse is unavailable' do
    hide_const('Legion::Extensions::Synapse::Integration')
    expect(described_class.check_subtasks(**options)).to include(created: 0, subtasks: 0)
    expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
    expect(receiver).to be_empty
  end

  it 'revalidates the persisted tenant after evaluation before creating the child' do
    allow(integration).to receive(:evaluate_relationship) do
      parent.update(tenant_id: nil)
      { wrapped: true, allowed: true, signal_id: 42, result: { status: 'ready' } }
    end
    expect(described_class.check_subtasks(**options)).to include(created: 0, subtasks: 0)
    expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
    expect(receiver).to be_empty
  end

  it 'preserves independent ordinary relationships for the same trigger and ignores unrelated rows' do
    ordinary = Legion::Data::Model::Relationship.create(trigger_id: fixture[:trigger].id, action_id: fixture[:action].id, allow_new_chains: true)
    40.times do |index|
      Legion::Data::Model::Relationship.create(trigger_id: fixture[:action].id, action_id: fixture[:trigger].id,
                                               name: "existing #{index}", active: true, allow_new_chains: true)
    end
    allow(integration).to receive(:evaluate_relationship).with(hash_including(relationship_id: ordinary.id)).and_return(wrapped: false)
    expect(described_class.check_subtasks(**options)).to include(created: 2)
    messages = Array.new(2) { receiver.pop(timeout: 2) }.to_h { |message| [message[:relationship_id], message] }
    expect(messages.fetch(ordinary.id)).to include(args: receipt, function_args: options[:original_args])
    expect(messages.fetch(relationship.id)).to include(args: { status: 'ready' })
    expect(integration).to have_received(:evaluate_relationship).twice
    expect(Legion::Data::Model::Relationship.where(active: true).count).to eq(42)
    expect(receiver).to be_empty
  end

  it 'does not count a skipped review against the fanout limit of another relationship' do
    ordinary = Legion::Data::Model::Relationship.create(trigger_id: fixture[:trigger].id, action_id: fixture[:action].id, allow_new_chains: true)
    allow(integration).to receive(:evaluate_relationship).with(hash_including(relationship_id: ordinary.id)).and_return(wrapped: false)
    Legion::Settings.with_overlay(extensions: { tasker: { execution: { max_fanout: 1 } } }) do
      expect(described_class.check_subtasks(**options, result: receipt.merge(status: :drafted))).to include(created: 1)
    end
    expect(receiver.pop(timeout: 2)).to include(relationship_id: ordinary.id)
    expect(integration).to have_received(:evaluate_relationship).once
  end
end

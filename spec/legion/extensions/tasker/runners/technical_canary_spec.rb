# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/runners/check_subtask'
require 'legion/extensions/tasker/runners/fetch_delayed'
require 'legion/extensions/tasker/runners/updater'

RSpec.describe Legion::Extensions::Tasker::Runners::CheckSubtask, 'measured technical deliveries' do
  let(:integration) { double('SynapseIntegration') }
  let(:wrapper) { double('RelationshipWrapper') }
  let(:fixture) { seed_relationship(name: 'github.technical.eval', relationship_type: 'technical_canary') }
  let(:parent) { Legion::Data::Model::Task[fixture[:parent][:id]] }
  let(:relationship) { fixture[:relationship] }
  let(:receiver) { bind_task_receiver(exchange: 'example') }
  let(:result) { { success: true, repository: 'project/core', events: [{ event_id: 'change:123', revision: 'adjustment' }] } }
  let(:options) do
    completion_options(fixture: fixture, required_parent_status: 'task.completed', result: result, original_args: { note: 'unrelated' })
  end

  before do
    parent.update(tenant_id: 'tenant', results: Legion::JSON.dump(result))
    stub_const('Legion::Extensions::Synapse::Integration', integration)
    stub_const('Legion::Extensions::Synapse::Helpers::TechnicalCanary', Module.new)
    stub_const('Legion::Extensions::Synapse::Helpers::RelationshipWrapper', wrapper)
    allow(wrapper).to receive(:status).with(relationship_id: relationship.id)
                                      .and_return(success: true, enrolled: true, source_function_id: fixture[:trigger].id,
                                                  target_function_id: fixture[:action].id, synapse_id: 5)
    allow(integration).to receive(:evaluate_relationship).and_return(wrapped: true, allowed: true, signal_id: 13, result: result)
    allow(integration).to receive(:attach_task).and_return(success: true)
    receiver
  end

  it 'publishes only the stored receipt and uses the same child on redelivery' do
    allow(integration).to receive(:attach_task) do |task_id:, **|
      expect(Legion::Data::Model::Task[task_id].status).to eq('task.dispatching')
      expect(Legion::Data::Model::Task.where(status: 'task.delayed')).to be_empty
      expect(receiver).to be_empty
      { success: true }
    end
    first = described_class.check_subtasks(**options)
    expect(first).to include(created: 1)
    child = Legion::Data::Model::Task[first[:task_ids].first]
    expect(child.values).to include(parent_id: parent.id, tenant_id: 'tenant', relationship_id: relationship.id, status: 'task.queued')
    expect(child.function_args).to eq(parent.results)
    expect(receiver.pop(timeout: 2)).to include(task_id: child.id, args: result, results: result, parent_id: parent.id)
    expect(child.payload).not_to include('unrelated')
    expect(described_class.check_subtasks(**options)).to include(created: 0, task_ids: [child.id])
    expect(integration).to have_received(:evaluate_relationship).once
    expect(integration).to have_received(:attach_task).once
    expect(receiver).to be_empty
  end

  it 'rolls back the immediate reservation if the signal could not be attached' do
    allow(integration).to receive(:attach_task).and_raise(Sequel::Error, 'signal not claimed')
    expect { described_class.check_subtasks(**options) }.to raise_error(Sequel::Error, 'signal not claimed')
    expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
    expect(receiver).to be_empty
  end

  %i[failed spooled unknown].each do |status|
    it "does not republish a technical child on a repeated completion after #{status}" do
      allow(Legion::Transport::Publisher).to receive(:publish).and_return(accepted: false, status: status)
      expect { described_class.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected, /#{status}/)
      child = Legion::Data::Model::Task.first(parent_id: parent.id)
      expect(child.status).to eq('task.queued')
      expect(described_class.check_subtasks(**options)).to include(created: 0, task_ids: [child.id])
      expect(Legion::Transport::Publisher).to have_received(:publish).once
      expect(integration).to have_received(:attach_task).once
    end
  end

  it 'reuses the reservation and signal after a negative broker acknowledgement' do
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(accepted: false, status: :nacked)
    expect { described_class.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected, /nacked/)
    child = Legion::Data::Model::Task.first(parent_id: parent.id)
    expect(child.status).to eq('task.dispatching')
    allow(Legion::Transport::Publisher).to receive(:publish).and_call_original
    expect(described_class.check_subtasks(**options)).to include(created: 0, task_ids: [child.id])
    expect(receiver.pop(timeout: 1)).to include(task_id: child.id, args: result)
    expect(child.refresh.status).to eq('task.queued')
    expect(integration).to have_received(:evaluate_relationship).once
    expect(receiver).to be_empty
  end

  it 'keeps a confirmed pre-publication failure retryable on the same child' do
    Legion::Settings.with_overlay(transport: { messages: { encrypt: true } }, crypt: { cs_encrypt_ready: false }) do
      expect { described_class.check_subtasks(**options) }.to raise_error(Legion::Transport::EncryptionNotReady)
    end
    child = Legion::Data::Model::Task.first(parent_id: parent.id)
    expect(child.status).to eq('task.dispatching')
    expect(receiver).to be_empty
    expect(described_class.check_subtasks(**options)).to include(created: 0, task_ids: [child.id])
    expect(receiver.pop(timeout: 1)).to include(task_id: child.id, args: result)
    expect(integration).to have_received(:evaluate_relationship).once
    expect(receiver).to be_empty
  end

  it 'does not undo a result committed before the publisher reported a rejection' do
    allow(Legion::Transport::Publisher).to receive(:publish) do
      child = Legion::Data::Model::Task.first(parent_id: parent.id)
      Legion::Extensions::Tasker::Runners::Updater.update_status(task_id: child.id, status: 'task.completed')
      { accepted: false, status: :unroutable }
    end
    expect { described_class.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected, /unroutable/)
    child = Legion::Data::Model::Task.first(parent_id: parent.id)
    expect(child.status).to eq('task.completed')
    expect(described_class.check_subtasks(**options)).to include(created: 0, task_ids: [child.id])
    expect(Legion::Transport::Publisher).to have_received(:publish).once
  end

  it 'preserves one delivery through concurrent checks, a lost confirmation and a late result', :concurrent_dispatch do
    release = Queue.new
    input = options
    allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |publish, **args|
      sent = publish.call(**args)
      raise 'publication stalled' unless release.pop(timeout: 5)

      sent.merge(accepted: false, status: :confirm_timeout)
    end
    worker = Thread.new do
      Legion::Settings.with_overlay(data: { connected: true }, transport: { messages: { encrypt: false } }) do
        expect { described_class.check_subtasks(**input) }.to raise_error(Legion::Transport::PublishRejected, /confirm_timeout/)
      end
    end
    message = receiver.pop(timeout: 3)
    expect(message).to include(parent_id: parent.id, args: result)
    child = Legion::Data::Model::Task[message.fetch(:task_id)]
    expect(described_class.check_subtasks(**input)).to include(created: 0, task_ids: [child.id])
    release << true
    worker.value
    expect(child.refresh.status).to eq('task.queued')
    expect(described_class.check_subtasks(**input)).to include(created: 0, task_ids: [child.id])
    expect(Legion::Extensions::Tasker::Runners::Updater.update_status(task_id: child.id, status: 'task.completed')).to include(changed: true)
    expect(described_class.check_subtasks(**input)).to include(created: 0, task_ids: [child.id])
    expect(child.refresh.status).to eq('task.completed')
    expect(integration).to have_received(:attach_task).once
    expect(Legion::Transport::Publisher).to have_received(:publish).once
    expect(receiver).to be_empty
  ensure
    release << true
    worker&.join
    extension_id = fixture[:trigger].runner[:extension_id]
    Legion::Data::Model::Task.where(parent_id: parent.id).delete
    parent.delete
    relationship.delete
    Legion::Data::Model::Extension.where(id: extension_id).delete
  end

  it 'ignores polls, mismatched receipts, private or empty work before creating a signal' do
    cases = [options.except(:task_id, :required_parent_status), options.except(:required_parent_status),
             options.merge(gaia_private: true), options.merge(result: result.merge(events: [])), options.merge(result: [result]),
             options.merge(result: result.merge(repository: 'project/other'))]
    cases.each { |payload| expect(described_class.check_subtasks(**payload)).to include(created: 0) }
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(receiver).to be_empty
  end

  it 'never falls back to an ordinary route without an enrolled Synapse or an exact signal' do
    [{ wrapped: false }, { wrapped: true, allowed: true, result: result },
     { wrapped: true, allowed: true, signal_id: 42, result: result.merge(events: []) }].each do |evaluation|
      allow(integration).to receive(:evaluate_relationship).and_return(evaluation)
      expect(described_class.check_subtasks(**options)).to include(created: 0)
    end
    expect(receiver).to be_empty
  end

  %w[Integration Helpers::TechnicalCanary].each do |component|
    it "returns a valid check to the subscription for retry without Synapse #{component}" do
      name = "Legion::Extensions::Synapse::#{component}"
      original = Object.const_get(name, false)
      hide_const(name)
      expect(described_class.check_subtasks(**options.except(:required_parent_status))).to include(created: 0)
      expect(described_class.check_subtasks(**options, result: result.merge(events: []))).to include(created: 0)
      expect { described_class.check_subtasks(**options) }
        .to raise_error(Legion::Extensions::Tasker::Helpers::TaskFinder::SynapseUnavailable)
      expect(integration).not_to have_received(:evaluate_relationship)
      expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
      expect(receiver).to be_empty

      stub_const(name, original)
      expect(described_class.check_subtasks(**options)).to include(created: 1)
      expect(described_class.check_subtasks(**options)).to include(created: 0)
      expect(integration).to have_received(:evaluate_relationship).once
      expect(receiver.pop(timeout: 2)).to include(parent_id: parent.id, args: result)
      expect(receiver).to be_empty
    end
  end

  it 'discards work if the parent receipt changes between evaluation and child creation' do
    allow(integration).to receive(:evaluate_relationship) do
      parent.update(results: nil)
      { wrapped: true, allowed: true, signal_id: 13, result: result }
    end
    expect(described_class.check_subtasks(**options)).to include(created: 0)
    expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
    expect(receiver).to be_empty
  end

  it 'retries eligible receipts while the old loaded integration is disabled' do
    allow(integration).to receive(:available?).and_return(false)
    expect { described_class.check_subtasks(**options) }.to raise_error(Legion::Extensions::Tasker::Helpers::TaskFinder::SynapseUnavailable)
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
    allow(integration).to receive(:available?).and_return(true)
    expect(described_class.check_subtasks(**options)).to include(created: 1)
    expect(described_class.check_subtasks(**options)).to include(created: 0)
    expect(receiver.pop(timeout: 2)).to include(parent_id: parent.id)
    expect(receiver).to be_empty
  end

  it 'rechecks enrollment before resuming a rejected publication' do
    @tasker_queues.first.unbind('example', routing_key: '#')
    expect { described_class.check_subtasks(**options) }.to raise_error(Legion::Transport::PublishRejected)
    child = Legion::Data::Model::Task.first(parent_id: parent.id)
    expect(child.status).to eq('task.dispatching')
    @tasker_queues.first.bind('example', routing_key: '#')
    allow(wrapper).to receive(:status).and_return(success: true, enrolled: false)
    expect(Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: child.created + 1)).to include(dispatched: 0)
    expect(described_class.check_subtasks(**options)).to include(created: 0)
    expect(child.refresh.status).to eq('task.blocked')
    expect(receiver).to be_empty
  end
end

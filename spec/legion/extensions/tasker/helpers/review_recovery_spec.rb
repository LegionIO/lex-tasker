# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/actors/fetch_delayed_push'
require 'legion/extensions/tasker/runners/fetch_delayed'

RSpec.describe Legion::Extensions::Tasker::Helpers::TechnicalRecovery, 'workflow reviews' do
  let(:now) { Time.now }
  let(:worker) { described_class.new }
  let(:tasks) { Legion::Data::Model::Task }
  let(:review) { double('WorkflowReview', available?: true, review_route_id: 7) }
  let(:integration) { double('SynapseIntegration', available?: true) }
  let(:wrapper) { Module.new }
  let(:receiver) { bind_task_receiver(exchange: 'lex.synapse', tenant_id: nil) }
  let(:signals) { Legion::Data::Model::Synapse::SynapseSignal }
  let(:ready) { { success: true, status: 'ready' } }
  let(:decision) do
    { mode: 'transform', passed: true, transformed: false, result_digest: Digest::SHA256.hexdigest(Legion::JSON.dump({ status: 'ready' })) }
  end
  let(:source) { register('agentic_executive', wrapper::REVIEW_SOURCE, 'advance', 'goals', remote: false) }
  let(:target) { register('synapse', wrapper::REVIEW_TARGET, 'review_workflow', 'gaia_report', remote: true) }
  let(:activation) { Legion::JSON.dump({ after_task_id: 0 }) }
  let(:link) do
    Legion::Data::Model::Relationship.create(name: wrapper::REVIEW_NAME, relationship_type: wrapper::REVIEW_TYPE,
                                             trigger_id: source.id, action_id: target.id, allow_new_chains: true, active: true,
                                             status: 'active', options: activation, created: now - 90_000)
  end

  before do
    TASKER_SPEC_DB.create_table(:review_signals) do
      primary_key :id
      Integer :synapse_id
      String :evaluation_key
      String :evaluation_result
      Integer :task_id
      String :target_runner_class
      String :target_function
      String :downstream_outcome
      TrueClass :success_credit_pending
      TrueClass :passed_attention
      TrueClass :transform_success
      unique %i[synapse_id evaluation_key]
    end
    stub_const('Legion::Data::Model::Synapse::SynapseSignal', Class.new(Sequel::Model(:review_signals)))
    stub_const('Legion::Extensions::Synapse::Helpers::RelationshipWrapper', wrapper)
    stub_const('Legion::Extensions::Synapse::Helpers::WorkflowReview', double(new: review))
    stub_const('Legion::Extensions::Synapse::Integration', integration)
    wrapper.const_set(:REVIEW_NAME, 'gaia.workflow.review')
    wrapper.const_set(:REVIEW_TYPE, 'synapse_review')
    wrapper.const_set(:REVIEW_SOURCE, 'Legion::Extensions::Agentic::Executive::Runners::Goals')
    wrapper.const_set(:REVIEW_TARGET, 'Legion::Extensions::Synapse::Runners::GaiaReport')
    wrapper.const_set(:REVIEW_FUNCTION, 'review_workflow')
    allow(wrapper).to receive(:review_cutoff) { |options:| 0 if options == activation }
    allow(integration).to receive(:evaluate_relationship) do |evaluation_key:, payload:, **|
      signal = signals.find_or_create(synapse_id: 7, evaluation_key: evaluation_key) do |row|
        row.evaluation_result = Legion::JSON.dump(decision)
        row.passed_attention = true
        row.transform_success = true
        row.success_credit_pending = true
      end
      { wrapped: true, allowed: true, result: payload, signal_id: signal.id }
    end
    allow(integration).to receive(:attach_task) do |signal_id:, task_id:, runner_class:, function:|
      signals[signal_id].update(task_id: task_id, target_runner_class: runner_class, target_function: function)
    end
    link
    receiver
  end

  def register(name, namespace, function, queue, remote:)
    owner = Legion::Data::Model::Extension.create(name: name, namespace: namespace.partition('::Runners::').first, exchange: "lex.#{name}")
    runner = Legion::Data::Model::Runner.create(extension_id: owner.id, name: queue, queue: queue, namespace: namespace,
                                                routing_key: "lex.#{name}.runners.#{queue}")
    Legion::Data::Model::Function.create(runner_id: runner.id, name: function, remote_invocable: remote)
  end

  def parent(age: 120, **options)
    tasks.create({ function_id: source.id, status: 'task.completed', results: Legion::JSON.dump(ready), created: now - age }.merge(options))
  end

  def direct_check(source_task)
    Legion::Extensions::Tasker::Runners::CheckSubtask.check_subtasks(
      runner_class: wrapper::REVIEW_SOURCE, function: 'advance', task_id: source_task.id,
      required_parent_status: 'task.completed', result: ready, tenant_id: source_task[:tenant_id]
    )
  end

  def rejected_delivery(direct: false)
    source_task = parent
    @tasker_queues.first.unbind('lex.synapse', routing_key: '#')
    expect { direct ? direct_check(source_task) : worker.poll(now: now) }.to raise_error(Legion::Transport::PublishRejected)
    @tasker_queues.first.bind('lex.synapse', routing_key: '#')
    tasks.first(parent_id: source_task.id)
  end

  it 'uses the existing wake, creates only the review, and attaches before delivery without claiming an outcome' do
    source_task = parent
    sibling = Legion::Data::Model::Relationship.create(trigger_id: source.id, action_id: source.id, allow_new_chains: true)
    actor = Legion::Extensions::Tasker::Actor::FetchDelayedPush.allocate
    expect(actor.runner_class.push(**actor.args)).to include(requested: false, review_recovery: { examined: 1, created: 1, skipped: 0 })
    child = tasks.first(parent_id: source_task.id)
    expect(child.values).to include(relationship_id: link.id, status: 'task.queued', task_delay: 0)
    expect(signals.first.values).to include(task_id: child.id, downstream_outcome: nil, success_credit_pending: true)
    body = receiver.pop(timeout: 1)
    expect(body).to include(parent_id: source_task.id, master_id: source_task.id, task_id: child.id, args: { status: 'ready' })
    expect(body.keys & %i[review_recovery review_cutoff original_args function_args synapse_signal_id]).to be_empty
    described_class.new.poll(now: now + 120)
    expect(receiver).to be_empty
    expect(tasks.where(relationship_id: sibling.id)).to be_empty
    expect(signals.count).to eq(1)
  end

  it 'defers a recovery-created review child with a positive relationship delay' do
    link.update(delay: 5)
    source_task = parent

    expect(worker.poll(now: now)).to include(review_recovery: { examined: 1, created: 1, skipped: 0 })

    child = tasks.first(parent_id: source_task.id)
    expect(child.values).to include(relationship_id: link.id, status: 'task.delayed', task_delay: 5)
    expect(receiver).to be_empty
  end

  it 'honors the age window, current receipt, tenant and root task limits' do
    parent(age: 29)
    parent(age: 86_401)
    parent(updated: now - 3)
    parent(status: 'task.failed')
    parent(tenant_id: 'other')
    parent(cancelled_at: now)
    parent(results: '{')
    parent(results: Legion::JSON.dump(ready.merge(extra: true)))
    parent(results: Legion::JSON.dump(ready.merge(status: 'planned')))
    parent(parent_id: parent(results: nil).id)
    parent(relationship_id: link.id)
    expected = parent(age: 60)
    2.times { described_class.new.poll(now: now) }
    expect(receiver.pop(timeout: 1)).to include(parent_id: expected.id)
    expect(receiver).to be_empty
    expect(signals.count).to eq(1)
  end

  it 'requires active enrollment, an explicit cutoff and the registered, scoped destination' do
    parent
    allow(review).to receive(:review_route_id).and_return(nil)
    described_class.new.poll(now: now)
    allow(review).to receive(:review_route_id).and_return(7)
    link.update(options: nil)
    described_class.new.poll(now: now)
    link.update(options: activation)
    source.runner.extension.update(tenant_id: 'foreign')
    described_class.new.poll(now: now)
    source.runner.extension.update(tenant_id: nil)
    target.runner.update(routing_key: 'other.destination')
    described_class.new.poll(now: now)
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(receiver).to be_empty
  end

  it 'leaves all prior children and ambiguous signals alone' do
    %w[task.delayed task.dispatching task.queued task.running task.completed task.failed task.skipped task.cancelled task.unknown].each do |status|
      tasks.create(parent_id: parent.id, relationship_id: link.id, function_id: target.id, status: status)
    end
    tasks.create(parent_id: parent.id, function_id: target.id, status: 'task.queued')
    signals.create(synapse_id: 7, evaluation_key: "task:#{parent.id}:relationship:#{link.id}:child:0", task_id: 987)
    worker.poll(now: now)
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(receiver).to be_empty
    expect(signals.count).to eq(1)
  end

  it 'leaves ambiguous decisions untouched and delivers the next two independent ready reviews once' do
    [decision.except(:mode), decision.except(:result_digest), decision.merge(result_digest: 'other'), decision.merge(extra: true), decision].each do |value|
      signals.create(synapse_id: 7, evaluation_key: "task:#{parent.id}:relationship:#{link.id}:child:0", evaluation_result: Legion::JSON.dump(value),
                     success_credit_pending: true, passed_attention: value != decision, transform_success: true)
    end
    expected = [parent.id, parent.id]
    expect(worker.poll(now: now)).to include(review_recovery: { examined: 7, skipped: 5, created: 2 })
    described_class.new.poll(now: now + 120)
    expect(Array.new(2) { receiver.pop(timeout: 1)[:parent_id] }).to eq(expected)
    expect(receiver).to be_empty
    expect(signals.where(task_id: nil).count).to eq(5)
    expect(integration).to have_received(:evaluate_relationship).twice
  end

  it 'advances the bounded cursor past a non-ready parent without skipping the next eligible one' do
    parent(results: Legion::JSON.dump(ready.merge(status: 'drafted')))
    current = parent
    Legion::Settings.with_overlay(extensions: { tasker: { technical_recovery: { batch_size: 1 } } }) do
      expect(worker.poll(now: now, clock: 1)).to include(review_recovery: { examined: 1, skipped: 1, created: 0 })
      expect(worker.poll(now: now, clock: 60)).to be_nil
      expect(receiver).to be_empty
      worker.poll(now: now, clock: 61)
      expect(receiver.pop(timeout: 1)).to include(parent_id: current.id)
    end
  end

  it 'defers shutdown during attachment and resumes once with the unclaimed signal' do
    current = parent
    client = Legion::Settings[:client].merge(shutting_down: false)
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:client).and_return(client)
    allow(worker).to receive(:tasker_attach_synapse).and_wrap_original do |attach, **args|
      client[:shutting_down] = true
      attach.call(**args)
    end
    allow(integration).to receive(:available?) { !client[:shutting_down] }
    expect(worker.poll(now: now)).to include(status: :deferred, reason: :shutting_down, parent_id: current.id)
    expect(tasks.where(parent_id: current.id)).to be_empty
    expect(signals.first.task_id).to be_nil
    expect(receiver).to be_empty
    client[:shutting_down] = false
    2.times { described_class.new.poll(now: now) }
    expect(signals.count).to eq(1)
    expect(signals.first.task_id).to eq(receiver.pop(timeout: 1)[:task_id])
    expect(receiver).to be_empty
  end

  it 'rechecks competing legacy children inside the reservation transaction' do
    current = parent
    allow(worker).to receive(:tasker_evaluate_synapse).and_wrap_original do |evaluate, **args|
      result = evaluate.call(**args)
      tasks.create(parent_id: current.id, function_id: target.id, relationship_id: link.id, status: 'task.queued')
      result
    end
    worker.poll(now: now)
    expect(tasks.where(parent_id: current.id).count).to eq(1)
    expect(integration).not_to have_received(:attach_task)
    expect(receiver).to be_empty
  end

  it 'checks enrollment again before committing the new child' do
    current = parent
    allow(worker).to receive(:tasker_evaluate_synapse).and_wrap_original do |evaluate, **args|
      result = evaluate.call(**args)
      allow(review).to receive(:review_route_id).and_return(nil)
      result
    end
    worker.poll(now: now)
    expect(tasks.where(parent_id: current.id)).to be_empty
    expect(receiver).to be_empty
  end

  %i[confirm_timeout spooled failed].each do |status|
    it "does not release or resend a recovered review after #{status}" do
      current = parent
      allow(Legion::Transport::Publisher).to receive(:publish).and_return(accepted: false, status: status)
      expect { worker.poll(now: now) }.to raise_error(Legion::Transport::PublishRejected)
      expect(tasks.first(parent_id: current.id).status).to eq('task.queued')
      described_class.new.poll(now: now + 100)
      Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: now + 100)
      expect(Legion::Transport::Publisher).to have_received(:publish).once
    end
  end

  [false, true].each do |direct|
    context(direct ? 'on a direct completion' : 'on recovery') do
      let(:handler) { direct ? Legion::Extensions::Tasker::Runners::CheckSubtask : worker }
      let(:delayed) { Legion::Extensions::Tasker::Runners::FetchDelayed }

      it 'keeps the committed child out of the legacy delayed scan before the first publication' do
        source_task = parent
        allow(handler).to receive(:tasker_deliver) do
          child = tasks.first(parent_id: source_task.id)
          expect(child.status).to eq('task.dispatching')
          expect(tasks.where(status: 'task.delayed')).to be_empty
          expect(signals.first.task_id).to eq(child.id)
          expect(receiver).to be_empty
          raise 'stopped before publication'
        end
        expect { direct ? direct_check(source_task) : worker.poll(now: now) }.to raise_error('stopped before publication')
        child = tasks.first(parent_id: source_task.id)
        expect(delayed.fetch(now: now + 10)).to include(dispatched: 1)
        expect(delayed.fetch(now: now + 20)).to include(dispatched: 0)
        expect(receiver.pop(timeout: 1)).to include(task_id: child.id, parent_id: source_task.id, master_id: source_task.id, args: { status: 'ready' })
        expect(child.refresh.status).to eq('task.queued')
        expect(receiver).to be_empty
        expect(signals.count).to eq(1)
      end

      it 'retains the claim after a publisher raises following delivery' do
        source_task = parent
        allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |publish, **args|
          publish.call(**args)
          raise 'confirmation interrupted'
        end
        expect { direct ? direct_check(source_task) : worker.poll(now: now) }.to raise_error('confirmation interrupted')
        child = tasks.first(parent_id: source_task.id)
        expect(receiver.pop(timeout: 1)).to include(task_id: child.id, args: { status: 'ready' })
        expect(child.status).to eq('task.queued')
        direct_check(source_task)
        expect(delayed.fetch(now: now + 100)).to include(dispatched: 0)
        expect(Legion::Transport::Publisher).to have_received(:publish).once
        expect(receiver).to be_empty
      end

      it 'settles cancellation on the reserved child without touching an unrelated reservation' do
        child = rejected_delivery(direct: direct)
        unrelated = tasks.create(status: 'task.dispatching', task_delay: 0, cancelled_at: now, relationship_id: link.id)
        child.update(cancelled_at: now)
        expect(delayed.fetch(now: now + 100)).to include(dispatched: 0, cancelled: 1)
        expect(child.refresh.status).to eq('task.cancelled')
        expect(unrelated.refresh.status).to eq('task.dispatching')
        expect(receiver).to be_empty
      end

      it 'leaves work for the owning tenant and keeps ordinary delayed jobs moving' do
        child = rejected_delivery(direct: direct)
        source_task = tasks[child.parent_id]
        cli = tasks.create(function_id: target.id, status: 'task.delayed', task_delay: 0, function_args: Legion::JSON.dump({ job: 'cli' }))
        Legion::Settings.with_overlay(data: { tenant_id: 'other' }) do
          expect(direct_check(source_task)).to include(subtasks: 0)
          expect(delayed.fetch(now: now + 100)).to include(dispatched: 1)
          expect(child.refresh.status).to eq('task.dispatching')
          expect(receiver.pop(timeout: 1)).to include(task_id: cli.id)
        end
        expect(delayed.fetch(now: now + 100)).to include(dispatched: 1)
        expect(receiver.pop(timeout: 1)).to include(task_id: child.id)
        expect(receiver).to be_empty
      end
    end
  end

  it 'delivers a legacy unbounded direct review without enrolling it in recovery' do
    link.update(options: nil)
    source_task = parent
    expect(worker.poll(now: now)).to be_nil
    expect(direct_check(source_task)).to include(created: 1)
    expect(receiver.pop(timeout: 1)).to include(parent_id: source_task.id, args: { status: 'ready' })
    expect(receiver).to be_empty
  end

  it 'preserves a confirmed unsent child when encryption is unavailable' do
    source_task = parent
    Legion::Settings.with_overlay(transport: { messages: { encrypt: true } }, crypt: { cs_encrypt_ready: false }) do
      expect { direct_check(source_task) }.to raise_error(Legion::Transport::EncryptionNotReady)
    end
    child = tasks.first(parent_id: source_task.id)
    expect(child.status).to eq('task.dispatching')
    expect(receiver).to be_empty
    expect(direct_check(source_task)).to include(created: 0)
    expect(receiver.pop(timeout: 1)).to include(task_id: child.id)
    expect(receiver).to be_empty
  end

  it 'preserves the master of a tracked ordinary completion and accepts equivalent saved JSON' do
    source_task = parent(master_id: parent.id)
    @tasker_queues.first.unbind('lex.synapse', routing_key: '#')
    expect { direct_check(source_task) }.to raise_error(Legion::Transport::PublishRejected)
    child = tasks.first(parent_id: source_task.id)
    child.update(function_args: '{ "status": "ready" }')
    @tasker_queues.first.bind('lex.synapse', routing_key: '#')
    expect(direct_check(source_task)).to include(created: 0)
    expect(receiver.pop(timeout: 1)).to include(task_id: child.id, master_id: source_task.master_id)
    expect(receiver).to be_empty
  end

  it 'does not replace an unkeyed terminal child on direct completion' do
    source_task = parent
    existing = tasks.create(parent_id: source_task.id, relationship_id: link.id, function_id: target.id, status: 'task.exception')
    expect(direct_check(source_task)).to include(created: 0)
    expect(tasks.where(parent_id: source_task.id).count).to eq(1)
    expect(existing.refresh.status).to eq('task.exception')
    expect(integration).not_to have_received(:evaluate_relationship)
    expect(receiver).to be_empty
  end

  %i[prefix tenant enrollment cutoff signal digest type].each do |change|
    it "blocks a stale direct review on a repeated completion after #{change}" do
      child = rejected_delivery(direct: true)
      case change
      when :prefix then target.runner.update(routing_key: 'changed')
      when :tenant then target.update(tenant_id: 'other')
      when :enrollment then allow(review).to receive(:review_route_id).and_return(nil)
      when :cutoff then link.update(options: nil)
      when :signal then signals.first.update(passed_attention: false)
      when :digest then signals.first.update(evaluation_result: Legion::JSON.dump(decision.merge(result_digest: 'changed')))
      when :type then child.update(payload: Legion::JSON.dump(Legion::JSON.load(child.payload).except(:relationship_type)))
      end
      direct_check(tasks[child.parent_id])
      expect(child.refresh.status).to eq('task.blocked')
      expect(receiver).to be_empty
    end
  end

  it 'preserves older delayed reviews for their owner and checks their registered route without a recovery marker' do
    child = rejected_delivery(direct: true)
    saved = Legion::JSON.load(child.payload).except(:review_cutoff)
    child.update(status: 'task.delayed', payload: Legion::JSON.dump(saved))
    delayed = Legion::Extensions::Tasker::Runners::FetchDelayed
    Legion::Settings.with_overlay(data: { tenant_id: 'other' }) do
      expect(delayed.fetch(now: now + 100)).to include(dispatched: 0)
      expect(child.refresh.status).to eq('task.delayed')
    end
    target.runner.update(routing_key: 'other')
    expect(delayed.fetch(now: now + 100)).to include(dispatched: 0)
    expect(child.refresh.status).to eq('task.blocked')
    expect(receiver).to be_empty
  end

  it 'allows only the existing delayed worker to deliver a definite rejection' do
    child = rejected_delivery
    expect(child.status).to eq('task.dispatching')
    expect(signals.first.task_id).to eq(child.id)
    described_class.new.poll(now: now + 100)
    expect(receiver).to be_empty
    Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: now + 100)
    expect(receiver.pop(timeout: 1)).to include(task_id: child.id)
    expect(signals.count).to eq(1)
    expect(receiver).to be_empty
  end

  %i[cutoff enrollment prefix tenant].each do |change|
    it "blocks delayed delivery after a change to #{change}" do
      child = rejected_delivery
      case change
      when :cutoff then link.update(options: nil)
      when :enrollment then allow(review).to receive(:review_route_id).and_return(nil)
      when :prefix then target.runner.update(routing_key: 'changed')
      when :tenant then target.update(tenant_id: 'other')
      end
      Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: now + 100)
      expect(child.refresh.status).to eq('task.blocked')
      expect(receiver).to be_empty
    end
  end
end

# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/runners/check_subtask'
require 'legion/extensions/tasker/runners/fetch_delayed'
require 'legion/extensions/tasker/runners/task_manager'
require 'legion/extensions/tasker/runners/updater'
require 'legion/transport/messages/check_subtask'
require 'legion/dispatch'
require 'legion/extensions/conditioner/client'
require 'legion/extensions/transformer/client'

RSpec.describe Legion::Extensions::Tasker::Runners::CheckSubtask do
  subject(:runner) { described_class }

  before do
    @received = bind_task_receiver(exchange: 'example')
    @staged = bind_task_receiver(exchange: 'task')
  end

  def graph_binding(fixture:, tenant_id: 'tenant')
    chain = fixture[:chain]
    { chain_id: chain.id, chain_name: chain[:name], root_function_id: fixture[:trigger].id,
      scope_kind: 'application', scope_ref: 'example', tenant_id: tenant_id,
      graph_revision: Legion::Extensions::Tasker::Runners::TaskManager.graph_revision(chain_id: chain.id, tenant_id: tenant_id).fetch(:graph_revision) }
  end

  it 'continues a directly submitted root once from its completed result and saved binding' do
    fixture = seed_bound_graph
    manager = Legion::Extensions::Tasker::Runners::TaskManager
    updater = Legion::Extensions::Tasker::Runners::Updater
    binding = graph_binding(fixture: fixture)
    context = { entry_binding: binding, tenant_id: 'tenant', source: 'example' }
    fields = { function_id: fixture[:trigger].id, args: { input: 1 }, context: context }
    count = Legion::Data::Model::Task.count
    root = manager.submit(**fields, idempotency_key: 'direct')
    expect(root).to include(created: true, publication_status: :unknown)
    delivery = @received.pop(timeout: 1)
    expect(delivery).to include(task_id: root[:task_id], function_id: fixture[:trigger].id, args: fields[:args])
    claim = updater.claim_execution(**fields, task_id: delivery[:task_id])
    expect(claim).to include(may_execute: true)
    result = { value: 42 }
    expect(updater.update_status(task_id: root[:task_id], function_id: fixture[:trigger].id, tenant_id: 'tenant',
                                 token: claim[:execution_token], attempt_id: claim[:attempt_id], status: 'task.completed', results: result))
      .to include(success: true, changed: true)
    check = delivery.merge(claim.slice(:execution_token, :attempt_id)).merge(required_parent_status: 'task.completed', result: result)
    first = runner.check_subtasks(**check)
    expect(first).to include(success: true, created: 1, subtasks: 1)
    child = Legion::Data::Model::Task[first[:task_ids].first]
    expect(child.values).to include(parent_id: root[:task_id], master_id: root[:task_id], relationship_id: fixture[:relationship].id)
    expect(Legion::JSON.load(child[:payload])).to include(entry_binding: binding)
    expect(@received.pop(timeout: 1)).to include(task_id: child.id, function_id: fixture[:action].id, args: result)
    expect(runner.check_subtasks(**check)).to include(created: 0, task_ids: [child.id])
    expect(manager.submit(**fields, idempotency_key: 'direct')).to include(created: false, task_id: root[:task_id], status: 'task.completed')
    expect(Legion::Data::Model::Task.count).to eq(count + 2)
    expect(@received).to be_empty
  end

  [0, 5].each do |delay|
    it "continues a committed local-only source to its eligible fleet action with a #{delay}s delay" do
      fixture = seed_bound_graph(delay: delay)
      source = fixture[:trigger]
      source.update(remote_invocable: false)
      local = Legion::Data::Model::Extension.create(name: 'local', namespace: 'Local', exchange: delay.positive? ? nil : 'local')
      source.runner.update(extension_id: local.id, namespace: 'Local::Source')
      chain_id = fixture[:chain].id
      local_edge = Legion::Data::Model::Relationship.create(chain_id: chain_id, trigger_id: source.id, action_id: source.id, delay: delay)
      binding = graph_binding(fixture: fixture)
      manager = Legion::Extensions::Tasker::Runners::TaskManager
      updater = Legion::Extensions::Tasker::Runners::Updater
      context = { entry_binding: binding, chain_id: chain_id, tenant_id: 'tenant' }
      expect(manager.submit(function_id: source.id, context: context, idempotency_key: 'remote'))
        .to include(success: false, created: false, reason: :graph_revision_unavailable)
      root = manager.generate_task_id(function_id: source.id, args: { input: 1 }, status: 'task.running', **context)
      target = { runner_class: 'Local::Source', function: 'produce' }
      result = { value: 42 }
      receipt = updater.update_status(task_id: root[:id], status: 'task.completed', function_id: source.id,
                                      tenant_id: 'tenant', runner_outcome: target, results: result)
      expect(receipt).to include(success: true, changed: true)
      check = Legion::Transport::Messages::CheckSubtask.new(**target, task_id: root[:id], tenant_id: 'tenant', chain_id: chain_id,
                                                                      required_parent_status: 'task.completed', result: result)
      delivery = Legion::JSON.load(check.encode_message).merge(check.headers.transform_keys(&:to_sym))
      expanded = runner.check_subtasks(**delivery)
      expect(expanded).to include(success: true, created: 1, subtasks: 1)
      expect(Legion::Data::Model::Task.where(relationship_id: local_edge.id)).to be_empty
      child = Legion::Data::Model::Task[expanded[:task_ids].first]
      expect(child.values).to include(parent_id: root[:id], master_id: root[:id], relationship_id: fixture[:relationship].id)
      expect(Legion::JSON.load(child[:payload])).to include(entry_binding: binding)
      if delay.positive?
        expect(@received).to be_empty
        expect(Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: child[:created] + delay)).to include(dispatched: 1)
      end
      packet = @received.pop(timeout: 1)
      expect(packet).to include(task_id: child.id, function_id: fixture[:action].id, args: result, chain_id: chain_id)
      claim = updater.claim_execution(task_id: child.id, function_id: fixture[:action].id, context: packet, args: result)
      expect(claim).to include(may_execute: true)
      expect(updater.update_status(task_id: child.id, function_id: fixture[:action].id, tenant_id: 'tenant', status: 'task.completed',
                                   token: claim[:execution_token], attempt_id: claim[:attempt_id], results: { received: true }))
        .to include(success: true, changed: true)
      expect(child.refresh[:status]).to eq('task.completed')
      expect(runner.check_subtasks(**delivery)).to include(created: 0, task_ids: [child.id])
      expect(Legion::Data::Model::Task[root[:id]].values).to eq(receipt[:task])
      expect(@received).to be_empty
      expect(@staged).to be_empty
    end
  end

  it 'holds an inactive or out-of-scope local source even with a matching graph revision' do
    fixture = seed_bound_graph
    parent = Legion::Data::Model::Task[fixture[:parent][:id]]
    input = completion_options(fixture: fixture, chain_id: fixture[:chain].id)
    [{ active: false }, { active: true, tenant_id: 'other' }].each do |attributes|
      fixture[:trigger].update(**attributes, remote_invocable: false)
      parent.update(tenant_id: 'tenant', results: Legion::JSON.dump(input[:results]),
                    payload: Legion::JSON.dump({ entry_binding: graph_binding(fixture: fixture) }))
      expect(runner.check_subtasks(**input)).to include(success: false, created: 0, reason: :graph_revision_unavailable)
    end
    expect(Legion::Data::Model::Task.where(parent_id: parent.id)).to be_empty
    expect(@received).to be_empty
  end

  context 'with an explicitly local bound destination' do
    let(:fetcher) { Legion::Extensions::Tasker::Runners::FetchDelayed }
    let(:fixture) { seed_bound_graph(options: Legion::JSON.dump({ local_operation: true })) }
    let(:ingress) { class_double('Legion::Ingress', run_admitted_local_root: { success: true }) }
    let(:jobs) { [] }

    before do
      fixture[:trigger].update(remote_invocable: false)
      stub_const('Legion::Ingress', ingress)
      allow(Legion::Dispatch).to receive(:submit) { |&job|
        jobs << job
        true
      }
    end

    def local_check(fixture:, output: { next: { value: 42 } }, tenant_id: 'tenant', **)
      binding = graph_binding(fixture: fixture, tenant_id: tenant_id)
      parent = Legion::Data::Model::Task[fixture[:parent][:id]]
      parent.update(tenant_id: tenant_id, results: Legion::JSON.dump(output), payload: Legion::JSON.dump({ entry_binding: binding }))
      completion_options(fixture: fixture, chain_id: binding[:chain_id], result: output, tenant_id: tenant_id)
    end

    it 'queues the mapped Hash once on the native local pool without publishing to the fleet' do
      fixture[:action].update(remote_invocable: false)
      fixture[:action].runner.extension.update(exchange: nil)
      fixture[:relationship].update(engine: 'jsonpath', transformation: '$.results.next')
      input = local_check(fixture: fixture, output: { outcome: 'accepted', next: { value: 2 } }, tenant_id: nil)
      assignment = Legion::Extensions::Tasker::Runners::TaskManager.next_assignment(task_id: input[:task_id], function_id: fixture[:action].id)
      expect(assignment).to include(success: true, relationship: include(relationship_id: fixture[:relationship].id))
      received = Queue.new
      allow(ingress).to receive(:run_admitted_local_root) { |**opts| received << opts }
      allow(Legion::Dispatch).to receive(:submit).and_call_original
      result = runner.check_subtasks(**input)
      expect(result).to include(success: true, created: 1)
      child = Legion::Data::Model::Task[result[:task_ids].first]
      expect(received.pop(timeout: 5)).to eq(task_id: child.id, args: { value: 2 })
      expect(child.refresh.values).to include(status: 'task.queued', parent_id: input[:task_id], master_id: input[:task_id],
                                              relationship_id: fixture[:relationship].id, function_id: fixture[:action].id)
      expect(Legion::JSON.load(child[:function_args])).to eq(value: 2)
      payload = Legion::JSON.load(child[:payload])
      expect(payload).to include(message_type: 'local', entry_binding: graph_binding(fixture: fixture, tenant_id: nil))
      expect(payload[:options]).to include(local_operation: true, args: { value: 2 }, task_id: child.id, tenant_id: nil)
      expect(payload[:options].keys & %i[exchange routing_key runner_routing_key]).to be_empty
      expect(runner.check_subtasks(**input)).to include(created: 0, task_ids: [child.id])
      expect(Legion::Dispatch).to have_received(:submit).once
      expect(@received).to be_empty
      expect(@staged).to be_empty
    ensure
      Legion::Dispatch.reset!
    end

    it 'honors a delayed local edge even if the action also accepts fleet work and ignores caller location' do
      fixture[:relationship].update(delay: 5)
      input = local_check(fixture: fixture, tenant_id: nil)
      result = runner.check_subtasks(**input, local_operation: false)
      child = Legion::Data::Model::Task[result[:task_ids].first]
      expect(jobs).to be_empty
      expect(fetcher.fetch(now: child[:created] + 5)).to include(dispatched: 1)
      expect(fetcher.fetch(now: child[:created] + 6)).to include(dispatched: 0)
      allow(ingress).to receive(:run_admitted_local_root).and_return({ success: false, status: 'task.blocked' })
      jobs.fetch(0).call
      expect(ingress).to have_received(:run_admitted_local_root).with(task_id: child.id, args: input[:result]).once
      expect(child.refresh.values).to include(status: 'task.queued', tenant_id: nil)
      expect(runner.check_subtasks(**input)).to include(created: 0, task_ids: [child.id])
      expect(jobs.size).to eq(1)
      expect(@received).to be_empty
    end

    it 'returns a rejected admission to delayed and does not replay an accepted job' do
      input = local_check(fixture: fixture)
      allow(Legion::Dispatch).to receive(:submit).and_return(false)
      rejected = runner.check_subtasks(**input)
      expect(rejected).to include(success: false, reason: :local_dispatch_rejected)
      child = Legion::Data::Model::Task[rejected[:task_id]]
      expect(child[:status]).to eq('task.delayed')
      allow(Legion::Dispatch).to receive(:submit).and_return(true)
      expect(runner.check_subtasks(**input)).to include(created: 0, task_ids: [child.id])
      expect(child.refresh[:status]).to eq('task.queued')
      expect(fetcher.fetch(now: Time.now + 60)).to include(dispatched: 0)
      expect(@received).to be_empty
    end

    it 'stops a cancelled child between local admission and execution' do
      result = runner.check_subtasks(**local_check(fixture: fixture))
      child = Legion::Data::Model::Task[result[:task_ids].first]
      child.update(cancelled_at: Time.now)
      jobs.fetch(0).call
      expect(ingress).not_to have_received(:run_admitted_local_root)
      expect(@received).to be_empty
    end

    it 'checks both stored argument copies against the parent mapping before a delayed local send' do
      fixture[:relationship].update(delay: 5, engine: 'jsonpath', transformation: '$.results.next')
      result = runner.check_subtasks(**local_check(fixture: fixture))
      child = Legion::Data::Model::Task[result[:task_ids].first]
      payload = Legion::JSON.load(child[:payload])
      payload[:options][:args] = { unrelated: true }
      child.update(payload: Legion::JSON.dump(payload), function_args: Legion::JSON.dump(payload[:options][:args]))
      expect(fetcher.fetch(now: child[:created] + 5)).to include(success: false, dispatched: 0, reason: :input_mismatch)
      expect(jobs).to be_empty
      expect(@received).to be_empty
    end

    it 'does not retry an indeterminate pool handoff or convert it into a fleet send' do
      input = local_check(fixture: fixture)
      allow(Legion::Dispatch).to receive(:submit).and_raise(IOError, 'lost response')
      expect { runner.check_subtasks(**input) }.to raise_error(IOError)
      child = Legion::Data::Model::Task.first(parent_id: input[:task_id])
      expect(child[:status]).to eq('task.queued')
      expect(runner.check_subtasks(**input)).to include(created: 0, task_ids: [child.id])
      expect(Legion::Dispatch).to have_received(:submit).once
      expect(@received).to be_empty
    end

    it 'requires the installed mapping client and refuses an absent selection' do
      fixture[:relationship].update(engine: 'jsonpath', transformation: '$.results.next')
      input = local_check(fixture: fixture, output: { other: 1 })
      expect(runner.check_subtasks(**input)).to include(success: false, created: 0, reason: :invalid_local_arguments)
      hide_const('Legion::Extensions::Transformer::Client')
      expect(runner.check_subtasks(**input)).to include(success: false, created: 0, reason: :transformer_unavailable)
      expect(jobs).to be_empty
      expect(@received).to be_empty
    end

    def strict_condition
      stub_const('Legion::Extensions::Conditioner::ConfigurationError', Class.new(ArgumentError))
      klass = Class.new do
        def validate_configuration!(require_objects:, **); end
        def decision_trace; end
      end
      stub_const('Legion::Extensions::Conditioner::Condition', klass)
      klass.new.tap { |condition| allow(klass).to receive(:new).and_return(condition) }
    end

    it 'maps only the selected input after the strict decision passes' do
      condition = strict_condition
      allow(condition).to receive(:validate_configuration!).with(require_objects: true)
      allow(condition).to receive(:decision_trace).and_return({ valid: true })
      predicate = { all: [{ fact: 'results.success', operator: 'equal', value: true }] }
      fixture[:relationship].update(conditions: Legion::JSON.dump(predicate), engine: 'jsonpath', transformation: '$.results.next')
      input = local_check(fixture: fixture, output: { success: true, next: { value: 2 } }, tenant_id: nil)
      result = runner.check_subtasks(**input)
      jobs.fetch(0).call
      expect(ingress).to have_received(:run_admitted_local_root).with(task_id: result[:task_ids].first, args: { value: 2 }).once
    end

    it 'skips a strict false predicate before mapping' do
      condition = strict_condition
      expect(condition).to receive(:validate_configuration!).with(require_objects: true).ordered
      expect(condition).to receive(:decision_trace).ordered.and_return({ valid: false })
      predicate = { all: [{ fact: 'results.outcome', operator: 'equal', value: 'accepted' }] }
      fixture[:relationship].update(conditions: Legion::JSON.dump(predicate), engine: 'jsonpath', transformation: '$.results.next')
      result = runner.check_subtasks(**local_check(fixture: fixture, output: { outcome: 'refused' }))
      expect(Legion::Data::Model::Task[result[:task_ids].first][:status]).to eq('task.skipped')
      expect(jobs).to be_empty
    end

    it 'holds malformed predicates and unavailable strict validation before mapping' do
      fixture[:relationship].update(conditions: Legion::JSON.dump({ all: [1] }), engine: 'jsonpath', transformation: '$.results.next')
      input = local_check(fixture: fixture)
      hide_const('Legion::Extensions::Conditioner::ConfigurationError')
      expect(runner.check_subtasks(**input)).to include(success: false, reason: :conditioner_unavailable)
      condition = strict_condition
      expect(condition).to receive(:validate_configuration!).with(require_objects: true).and_raise(Legion::Extensions::Conditioner::ConfigurationError)
      expect(condition).not_to receive(:decision_trace)
      expect(runner.check_subtasks(**input)).to include(success: false, reason: :invalid_local_condition)
      expect(jobs).to be_empty
    end

    it 'holds a local job when its persisted location changes before pickup' do
      runner.check_subtasks(**local_check(fixture: fixture))
      fixture[:relationship].update(options: '{}')
      expect { jobs.fetch(0).call }.to raise_error(Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch)
      expect(ingress).not_to have_received(:run_admitted_local_root)
      expect(@received).to be_empty
    end

    it 'holds malformed placement and never falls back to fleet if local execution is unavailable' do
      fixture[:relationship].update(options: Legion::JSON.dump({ local_operation: 'true' }))
      expect(runner.check_subtasks(**local_check(fixture: fixture))).to include(success: false, reason: :invalid_local_operation)
      fixture[:relationship].update(options: Legion::JSON.dump({ local_operation: true }))
      hide_const('Legion::Ingress')
      expect(runner.check_subtasks(**local_check(fixture: fixture))).to include(success: false, reason: :local_dispatch_unavailable)
      expect(jobs).to be_empty
      expect(@received).to be_empty
    end

    it 'does not let a caller select local delivery for a fleet edge' do
      fixture[:relationship].update(options: '{}')
      input = local_check(fixture: fixture)
      expect(runner.check_subtasks(**input, local_operation: true)).to include(created: 1)
      expect(@received.pop(timeout: 1)).to include(args: input[:result])
      expect(jobs).to be_empty
    end
  end

  it 'carries opaque occurrence metadata from a completed source through a delayed relationship and receiver claim' do
    fixture = seed_bound_graph(delay: 5)
    chain = fixture[:chain]
    parent = Legion::Data::Model::Task[fixture[:parent][:id]]
    metadata = { schedule_id: 31, occurrence_id: 42, definition_version: 5, source: 'scheduler' }
    options = metadata.merge(function_id: fixture[:trigger].id, function: 'produce', runner_class: 'Example::Source',
                             runner_routing_key: 'example.source.produce', routing_key: 'example.source.produce',
                             tenant_id: 'tenant', chain_id: chain.id, args: { input: 1 })
    payload = { message_type: 'dynamic', options: options, entry_binding: graph_binding(fixture: fixture) }
    parent.update(status: 'task.queued', tenant_id: 'tenant', payload: Legion::JSON.dump(payload), function_args: Legion::JSON.dump(options[:args]))
    updater = Legion::Extensions::Tasker::Runners::Updater
    result = { value: 42 }
    pickup = updater.claim_execution(task_id: parent.id, function_id: fixture[:trigger].id, args: options[:args], context: options)
    expect(pickup).to include(may_execute: true)
    receipt = options.slice(:runner_class, :function).merge(attempt_id: pickup[:attempt_id])
    outcome = updater.update_status(task_id: parent.id, status: 'task.completed', tenant_id: 'tenant',
                                    token: pickup[:execution_token], attempt_id: pickup[:attempt_id], runner_outcome: receipt, results: result)
    expect(outcome).to include(success: true, changed: true)
    expect(Legion::JSON.load(outcome[:task][:payload])).to include(payload)
    completed = options.merge(pickup.slice(:execution_token, :attempt_id))
    check = Legion::Transport::Messages::CheckSubtask.new(**completed, task_id: parent.id, required_parent_status: 'task.completed',
                                                                       result: result, original_args: options[:args])
    delivery = Legion::JSON.load(check.encode_message).merge(check.headers.transform_keys(&:to_sym))
    first = runner.check_subtasks(**delivery)
    expect(first).to include(success: true, created: 1, subtasks: 1)
    child = Legion::Data::Model::Task[first[:task_ids].first]
    expect(child.values).to include(parent_id: parent.id, master_id: parent.id, relationship_id: fixture[:relationship].id, status: 'task.delayed')
    expect(Legion::JSON.load(child[:payload])[:options]).to include(metadata)
    expect(@received).to be_empty
    expect(Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: child[:created] + 5)).to include(dispatched: 1)
    packet = @received.pop(timeout: 1)
    expect(packet).to include(metadata.merge(task_id: child.id, function_id: fixture[:action].id, args: result, chain_id: chain.id))
    claim = updater.claim_execution(task_id: child.id, function_id: fixture[:action].id, context: packet, args: result)
    expect(claim).to include(success: true, may_execute: true)
    expect(Legion::JSON.load(child.refresh[:payload])[:options]).to include(metadata)
    expect(runner.check_subtasks(**delivery)).to include(created: 0, task_ids: [child.id])
    expect(parent.refresh.values).to eq(outcome[:task])
    expect(Legion::Data::Model::Task.count).to eq(2)
    expect(@received).to be_empty
    expect(@staged).to be_empty
  end

  it 'holds delayed delivery and receiver pickup when a named child retained only the chain ID' do
    fixture = seed_bound_graph(allow_new_chains: true)
    parent_id = fixture[:parent][:id]
    identity = { parent_id: parent_id, master_id: parent_id, relationship_id: fixture[:relationship].id,
                 function_id: fixture[:action].id, tenant_id: 'tenant' }
    options = identity.merge(chain_id: fixture[:chain].id, args: { value: 42 }, function: 'consume', runner_class: 'Example::Target',
                             runner_routing_key: 'example.target.consume', routing_key: 'example.target.consume')
    fields = identity.merge(function_args: Legion::JSON.dump(options[:args]), payload: Legion::JSON.dump({ message_type: 'dynamic', options: options }))
    delayed = Legion::Data::Model::Task.create(**fields, status: 'task.delayed', task_delay: 1)
    queued = Legion::Data::Model::Task.create(**fields, status: 'task.queued')
    originals = [delayed.values.dup, queued.values.dup]
    expect(Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: delayed[:created] + 2))
      .to include(success: false, dispatched: 0, reason: :chain_binding_mismatch, task_id: delayed.id)
    expect(Legion::Extensions::Tasker::Runners::Updater.claim_execution(task_id: queued.id, function_id: fixture[:action].id,
                                                                        args: options[:args], context: options))
      .to include(may_execute: false, reason: :chain_binding_mismatch)
    expect([delayed.refresh.values, queued.refresh.values]).to eq(originals)
    expect(@received).to be_empty
  end

  it 'holds a new edge before first expansion and again before delivering a delayed child' do
    fixture = seed_bound_graph(delay: 3, allow_new_chains: true)
    chain = fixture[:chain]
    parent = Legion::Data::Model::Task[fixture[:parent][:id]]
    input = completion_options(fixture: fixture, chain_id: chain.id)
    expect(runner.check_subtasks(**input)).to include(created: 0, reason: :chain_binding_mismatch)
    parent.update(tenant_id: 'tenant', results: Legion::JSON.dump(input[:results]),
                  payload: Legion::JSON.dump({ entry_binding: graph_binding(fixture: fixture) }))
    original = parent.values.dup
    edge = { chain_id: chain.id, trigger_id: fixture[:trigger].id, action_id: fixture[:action].id }
    added = Legion::Data::Model::Relationship.create(edge)
    expect(runner.check_subtasks(**input)).to include(created: 0, reason: :graph_revision_mismatch)
    expect(Legion::Data::Model::Task.count).to eq(1)
    added.delete
    child = Legion::Data::Model::Task[runner.check_subtasks(**input)[:task_ids].first]
    saved = child.values.dup
    Legion::Data::Model::Relationship.create(edge)
    expect(Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: child[:created] + 4))
      .to include(dispatched: 0, reason: :graph_revision_mismatch, task_id: child.id)
    expect(parent.refresh.values).to eq(original)
    expect(child.refresh.values).to eq(saved)
    expect(@received).to be_empty
  end

  it 'holds a changed graph before child reuse and preserves its completed root' do
    fixture = seed_bound_graph
    chain = fixture[:chain]
    binding = graph_binding(fixture: fixture)
    parent = Legion::Data::Model::Task[fixture[:parent][:id]]
    parent.update(tenant_id: 'tenant', results: Legion::JSON.dump({ value: 42 }), payload: Legion::JSON.dump({ entry_binding: binding }))
    input = completion_options(fixture: fixture, chain_id: chain.id, required_parent_status: 'task.completed')
    control = runner.check_subtasks(**input)
    expect(control).to include(success: true, created: 1, subtasks: 1)
    expect(@received.pop(timeout: 1)).to include(parent_id: parent.id, args: { value: 42 })
    children = Legion::Data::Model::Task.where(parent_id: parent.id).all.map(&:values)
    Legion::Data::Model::Relationship.create(chain_id: chain.id, trigger_id: fixture[:trigger].id,
                                             action_id: fixture[:action].id, active: false)
    original = parent.values.dup
    result = runner.check_subtasks(**input)
    expect(result).to include(success: false, status: 'task.blocked', reason: :graph_revision_mismatch, created: 0, subtasks: 0)
    expect(parent.refresh.values).to eq(original)
    expect(Legion::Data::Model::Task.where(parent_id: parent.id).all.map(&:values)).to eq(children)
    expect(@received).to be_empty
    expect(@staged).to be_empty
  end

  stage_types = %w[dynamic subtask transform subtask] * 2
  %i[absent installed unavailable].each do |state|
    it "preserves all four immediate and delayed routes with optional observer #{state}" do
      case state
      when :absent then hide_const('Legion::Extensions::Synapse')
      when :installed then stub_const('Legion::Extensions::Synapse', Module.new)
      when :unavailable
        observer = Module.new
        def observer.const_missing(*) = raise 'unexpected observer lookup'
        stub_const('Legion::Extensions::Synapse', observer)
      end
      fixture = seed_bound_graph
      fixture[:trigger].update(remote_invocable: false)
      predicate = Legion::JSON.dump({ all: [{ fact: 'results.outcome', operator: 'equal', value: 'accepted' }] })
      mapping = '$.results.dispatch'
      stages = [
        {},
        { conditions: predicate },
        { transformation: mapping, engine: 'jsonpath' },
        { conditions: predicate, transformation: mapping, engine: 'jsonpath' }
      ]
      (stages.drop(1) + stages.map { |rules| rules.merge(delay: 5) }).each do |rules|
        Legion::Data::Model::Relationship.create({ chain_id: fixture[:chain].id, trigger_id: fixture[:trigger].id,
                                                  action_id: fixture[:action].id, allow_new_chains: false }.merge(rules))
      end
      output = { outcome: 'accepted', dispatch: { value: 2 } }
      binding = graph_binding(fixture: fixture)
      parent = Legion::Data::Model::Task[fixture[:parent][:id]]
      metadata = { schedule_id: 31, occurrence_id: 42, definition_version: 5 }
      payload = { entry_binding: binding, message_type: 'dynamic', options: metadata }
      parent.update(tenant_id: 'tenant', results: Legion::JSON.dump(output), payload: Legion::JSON.dump(payload))
      input = completion_options(fixture: fixture, result: output, chain_id: fixture[:chain].id, required_parent_status: 'task.completed')
      result = runner.check_subtasks(**input)
      expect(result).to include(success: true, created: 8, subtasks: 8)
      children = Legion::Data::Model::Task.where(id: result[:task_ids]).order(:id).all
      expect(children.map { |child| Legion::JSON.load(child[:payload])[:message_type] }).to eq(stage_types)
      expect(@received.pop(timeout: 1)).to include(args: output)
      immediate = Array.new(3) { @staged.pop(timeout: 1) }
      expect(immediate.map { |packet| packet[:function_id] }).to eq([fixture[:action].id] * 3)
      expect(children.first(3).map { |child| Legion::JSON.load(child[:payload])[:options][:routing_key] })
        .to eq(['example.target.consume', 'task.subtask.conditioner', 'task.subtask.transform'])
      expect(Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: children.last[:created] + 5)).to include(dispatched: 4)
      expect(@received.pop(timeout: 1)).to include(args: output, task_id: children[4].id)
      delayed = Array.new(3) { @staged.pop(timeout: 1) }
      keys = %i[conditions transformation engine function_id runner_routing_key args results]
      expect(delayed.map { |packet| packet.slice(*keys) }).to eq(immediate.map { |packet| packet.slice(*keys) })
      expect(delayed.last).to include(metadata.merge(task_id: children.last.id, conditions: predicate, transformation: mapping, engine: 'jsonpath'))
      children.each do |child|
        packet = Legion::JSON.load(child.refresh[:payload])
        expect(packet[:options]).to include(metadata)
        expect(packet).to include(entry_binding: binding, child_index: 0, relationship_snapshot: a_kind_of(Hash), target_revision: a_kind_of(String))
      end
      expect(Legion::Extensions::Tasker::Runners::Updater.update_status(task_id: children[1].id, status: 'task.completed'))
        .to include(changed: false, reason: :execution_claim_unavailable)
      expect(Legion::Extensions::Tasker::Runners::Updater.update_status(task_id: children[1].id, status: 'task.skipped',
                                                                        results: { passed: false })).to include(changed: true)
      expect(children[1].refresh[:status]).to eq('task.skipped')
      mapped = children[2]
      saved = Legion::JSON.load(mapped[:payload])
      final = saved.merge(message_type: 'dynamic', options: saved[:options].merge(args: { value: 2 }, routing_key: 'example.target.consume'))
      expect(Legion::Extensions::Tasker::Runners::Updater.update_status(task_id: mapped.id, expected_status: 'transformer.queued',
                                                                        status: 'task.queued', function_args: { value: 2 }, payload: final))
        .to include(success: true, changed: true)
      expect(runner.check_subtasks(**input)).to include(created: 0, task_ids: result[:task_ids])
      expect(Legion::JSON.load(mapped.refresh[:function_args])).to eq(value: 2)
      expect(@received).to be_empty
      expect(@staged).to be_empty
    end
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
    expect(child.values).to include(parent_id: fixture[:parent][:id], master_id: fixture[:parent][:id], status: 'task.queued', depth: 1, tenant_id: 'tenant')
    expect(message).to include(task_id: child.id, args: { value: 42 }, results: { value: 42 }, function_args: { original: 'input' },
                               principal_id: 'principal', tenant_id: 'tenant', schema: { value: 'integer' }, engine_options: { strict: true })
  end

  it 'routes a registered saved chain across multiple relationships, fanout and every optional stage combination' do
    fixture = seed_bound_graph(options: '{}')
    chain = fixture[:chain]
    condition = '{"==":[1,1]}'
    transformation = '{"value":42}'
    stages = [
      { conditions: nil, transformation: nil, delay: 0 },
      { conditions: condition, transformation: nil, delay: 0 },
      { conditions: nil, transformation: transformation, engine: 'erb', delay: 0 },
      { conditions: condition, transformation: transformation, engine: 'erb', delay: 5 }
    ]
    relationships = [fixture[:relationship]] + stages.drop(1).map do |stage|
      Legion::Data::Model::Relationship.create(trigger_id: fixture[:trigger].id, action_id: fixture[:action].id,
                                               chain_id: chain.id, allow_new_chains: false, **stage)
    end
    original = relationships.map { |relationship| relationship.values.dup }
    values = [{ value: 1 }, { value: 2 }]
    input = completion_options(fixture: fixture, chain_id: chain.id, results: values, master_id: -1, function_id: -1,
                               runner_routing_key: 'untrusted.route', routing_key: 'untrusted.route')
    expect(runner.check_subtasks(**input)).to include(created: 0, reason: :chain_binding_mismatch)
    parent = Legion::Data::Model::Task[fixture[:parent][:id]]
    parent.update(tenant_id: 'tenant', results: Legion::JSON.dump(values), payload: Legion::JSON.dump({ entry_binding: graph_binding(fixture: fixture) }))
    expect(runner.check_subtasks(**input, chain_id: chain.id + 1)).to include(created: 0, reason: :chain_binding_mismatch)
    result = runner.check_subtasks(**input)
    expect(result).to include(created: 8, subtasks: 8)
    expect(runner.check_subtasks(**input)).to include(created: 0, task_ids: result[:task_ids])
    children = Legion::Data::Model::Task.where(id: result[:task_ids]).order(:id).all
    children.each do |child|
      envelope = Legion::JSON.load(child[:payload])[:options]
      expect(child.values).to include(parent_id: fixture[:parent][:id], master_id: fixture[:parent][:id], tenant_id: 'tenant', depth: 1)
      expect(values).to include(Legion::JSON.load(child[:function_args]))
      expect(envelope).to include(chain_id: chain.id, function_id: fixture[:action].id, runner_routing_key: 'example.target.consume',
                                  function_args: { original: 'input' })
    end
    delayed = children.select { |child| child[:task_delay] == 5 }
    expect(delayed.length).to eq(2)
    fetcher = Legion::Extensions::Tasker::Runners::FetchDelayed
    # Separate guarded inserts can fall on opposite sides of a clock tick.
    first_due, last_due = delayed.map { |child| child[:created] + child[:task_delay] }.minmax
    expect(fetcher.fetch(now: first_due - 1)).to include(dispatched: 0)
    expect(fetcher.fetch(now: last_due)).to include(dispatched: 2)
    expect(fetcher.fetch(now: last_due + 1)).to include(dispatched: 0)
    direct = Array.new(2) { @received.pop(timeout: 1) }
    staged = Array.new(6) { @staged.pop(timeout: 1) }
    expect(direct.map { |message| message[:args] }).to eq(values)
    expect(staged.count { |message| message[:conditions] == condition }).to eq(4)
    expect(staged.count { |message| message[:transformation] == transformation }).to eq(4)
    expect(relationships.map { |relationship| relationship.refresh.values }).to eq(original)
  end

  it 'blocks an unsupported selected relationship before inserting or sending any sibling child' do
    fixture = seed_relationship
    unsupported = Legion::Data::Model::Relationship.create(trigger_id: fixture[:trigger].id, action_id: fixture[:action].id,
                                                           allow_new_chains: true, relationship_type: 'unsupported-example')
    original = unsupported.values.dup
    expect(runner.check_subtasks(**completion_options(fixture: fixture)))
      .to include(success: false, status: 'task.blocked', reason: :unsupported_relationship_type,
                  relationship_id: unsupported.id, created: 0, subtasks: 0)
    expect(Legion::Data::Model::Task.where(parent_id: fixture[:parent][:id])).to be_empty
    expect(unsupported.refresh.values).to eq(original)
    expect(@received).to be_empty
    expect(@staged).to be_empty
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
    children = Legion::Data::Model::Task.where(id: first[:task_ids]).order(:id).all
    children.each_with_index do |child, index|
      expect(Legion::JSON.load(child[:payload])[:child_index]).to eq(index)
      key = "task:#{fixture[:parent][:id]}:relationship:#{fixture[:relationship].id}:child:#{index}"
      expect(child[:idempotency_key]).to eq(Legion::Data::Model::Task.idempotency_key_for(key))
    end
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

    it 'lets the subscription retry an early check before selecting or creating children' do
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
      migrate_tasker_fixture(name: 'legacy_claims')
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
      migrate_tasker_fixture(name: 'legacy_claims')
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

    it 'matches the committed result independently of unrelated completion metadata' do
      stored = { ready: true }
      parent.update(relationship_id: fixture[:relationship].id, results: Legion::JSON.dump(stored))
      expect(runner.check_subtasks(**options, result: stored, owner_hint: true)).to include(created: 1, subtasks: 1)
      expect(@received.pop(timeout: 1)).to include(args: stored)
    end

    it 'retains legacy behavior for a completed relationship with only a stored status' do
      parent.update(relationship_id: fixture[:relationship].id)
      expect(runner.check_subtasks(**options)).to include(created: 1)
      expect(runner.check_subtasks(**options)).to include(created: 0)
    end
  end
end

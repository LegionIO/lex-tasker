# frozen_string_literal: true

require 'spec_helper'
require 'legion/dispatch'
require 'legion/extensions/tasker/runners/task_manager'
require 'legion/extensions/tasker/runners/check_subtask'
require 'legion/extensions/tasker/runners/fetch_delayed'
require 'legion/extensions/tasker/runners/updater'
require 'legion/extensions/transformer/client'

RSpec.describe Legion::Extensions::Tasker::Runners::TaskManager, '.submit_local_root' do
  subject(:manager) { described_class }

  let(:tasks) { Legion::Data::Model::Task }
  let(:fixture) { seed_bound_graph(options: Legion::JSON.dump({ local_operation: true }), engine: 'jsonpath', transformation: '$.results.next') }
  let(:tenant) { nil }
  let(:origin) { { invocation_ref: 7, invocation_digest: 'a' * 64 } }
  let(:args) { { project_ref: 'project-1', request_ref: 'request-1' } }
  let(:binding) do
    chain = fixture.fetch(:chain)
    origin.merge(chain_id: chain.id, chain_name: chain[:name], root_function_id: fixture[:trigger].id,
                 tenant_id: tenant, scope_kind: 'project', scope_ref: 'scope-1', request_kind: 'construct',
                 request_revision: 1, request_digest: 'b' * 64,
                 graph_revision: manager.graph_revision(chain_id: chain.id, tenant_id: tenant).fetch(:graph_revision))
  end
  let(:admission) { { source: 'owner', tenant_id: tenant, entry_binding: binding, idempotency_key: 'request-1-v1' } }
  let(:fields) do
    { function_id: fixture[:trigger].id, args: args, context: admission.merge(local_operation: true), idempotency_key: admission[:idempotency_key] }
  end
  let(:ingress) { Module.new }
  let(:jobs) { [] }
  let(:checker) { Legion::Extensions::Tasker::Runners::CheckSubtask }

  before do
    stub_const('Legion::Ingress', ingress)
    allow(ingress).to receive(:with_admission).with(function_id: fixture[:trigger].id, args: args, source: 'owner', origin: origin) do |&block|
      block.call(admission)
    end
    allow(ingress).to receive(:run_admitted_local_root).and_return({ success: true })
    allow(Legion::Dispatch).to receive(:submit) { |&job|
      jobs << job
      true
    }
  end

  it 'keeps the native admission helper off generated routes and subscriptions' do
    expect(manager).to respond_to(:submit_local_root)
    expect(manager.public_instance_methods(false) | manager.methods(false)).not_to include(:submit_local_root)
  end

  it 'runs one tenantless Requests root and maps its committed result to one local Construction child' do
    fixture[:trigger].update(name: 'submit', remote_invocable: true)
    fixture[:trigger].runner.update(namespace: 'Example::Requests')
    fixture[:action].update(name: 'construct', remote_invocable: true)
    fixture[:action].runner.update(namespace: 'Example::Construction')
    admission.merge!(principal_id: 'registered-owner', principal_type: :human, principal_source: :process, operation_owner: :process)
    expect(Legion::Transport::Publisher).not_to receive(:publish)
    initial = tasks.count
    receipt = manager.submit_local_root(**fields)
    expect(receipt).to include(success: true, created: true, scheduled: true, published: false, status: 'task.queued')
    root = tasks[receipt.fetch(:task_id)]
    expect(root.values).to include(parent_id: nil, master_id: nil, relationship_id: nil, tenant_id: nil)
    expect(root[:bound_submission_key]).to eq(root[:idempotency_key])
    saved = Legion::JSON.load(root[:payload])
    expect(saved).to include(message_type: 'local', entry_binding: binding, target_revision: a_string_matching(/\A[0-9a-f]{64}\z/))
    expect(saved[:options]).to include(source: 'owner', chain_id: binding[:chain_id], tenant_id: nil, local_operation: true,
                                       args: args, runner_class: 'Example::Requests', function: 'submit')
    expect(saved[:options]).to include(principal_id: 'registered-owner', principal_type: 'human', principal_source: 'process', operation_owner: 'process')
    expect(saved[:options]).not_to have_key(:principal_authenticated)
    expect(saved[:options].keys & %i[exchange routing_key runner_routing_key]).to be_empty
    expect(saved).not_to have_key(:publication)
    expect(manager.submit_local_root(**fields)).to include(created: false, task_id: root.id)
    expect(jobs.size).to eq(1)
    jobs.shift.call
    expect(ingress).to have_received(:run_admitted_local_root).with(task_id: root.id, args: args).once
    expect(manager.next_assignment(task_id: root.id, function_id: fixture[:action].id))
      .to include(success: true, entry_binding: binding, relationship: include(relationship_id: fixture[:relationship].id))

    refs = { scope_ref: 'scope-1', operation_id: 'build', input_ref: 'material-1', input_digest: 'c' * 64 }
    result = { success: true, construction_policy: 'artifact_only', next: refs }
    root.update(status: 'task.completed', results: Legion::JSON.dump(result))
    check = { runner_class: 'Example::Requests', function: 'submit', task_id: root.id, result: result, source: 'api',
              principal_id: 'spoofed', principal_authenticated: true, principal_source: 'spoofed' }
    expect(checker.check_subtasks(**check, result: result.merge(next: {}))).to include(success: false, reason: :parent_mismatch)
    first = checker.check_subtasks(**check)
    expect(first).to include(success: true, created: 1, subtasks: 1)
    child = tasks[first[:task_ids].first]
    expect(child.values).to include(parent_id: root.id, master_id: root.id, relationship_id: fixture[:relationship].id,
                                    function_id: fixture[:action].id, status: 'task.queued', tenant_id: nil)
    expect(Legion::JSON.load(child[:function_args])).to eq(refs)
    payload = Legion::JSON.load(child[:payload])
    expect(payload).to include(message_type: 'local', entry_binding: binding, relationship_snapshot: include(id: fixture[:relationship].id))
    expect(payload[:options]).to include(local_operation: true, source: 'owner', chain_id: binding[:chain_id], args: refs,
                                         principal_id: 'registered-owner', principal_type: 'human', principal_source: 'process', operation_owner: 'process')
    expect(payload[:options]).not_to have_key(:principal_authenticated)
    expect(payload[:options].keys & %i[exchange routing_key runner_routing_key]).to be_empty
    expect(checker.check_subtasks(**check)).to include(created: 0, task_ids: [child.id])
    expect(manager.submit_local_root(**fields)).to include(created: false, task_id: root.id, status: 'task.completed')
    expect(jobs.size).to eq(1)
    jobs.shift.call
    expect(ingress).to have_received(:run_admitted_local_root).with(task_id: child.id, args: refs).once
    expect(tasks.count).to eq(initial + 2)
  end

  it 'retains an authenticated origin and refuses owner drift at root replay and delayed child execution' do
    fixture[:relationship].update(delay: 5)
    verified = { principal_id: 'user-1', principal_type: 'human', originating_principal_id: 'user-1',
                 originating_principal_type: 'human', principal_source: 'jwt', principal_authenticated: true }
    admission.merge!(verified)
    root = tasks[manager.submit_local_root(**fields).fetch(:task_id)]
    expect(Legion::JSON.load(root[:payload])[:options]).to include(verified)
    jobs.shift.call
    admission[:principal_id] = 'user-2'
    other = fields.merge(context: admission.merge(local_operation: true))
    expect(manager.submit_local_root(**other)).to include(success: false, created: false, reason: :idempotency_conflict)

    result = { next: { input_ref: 'item' } }
    root.update(status: 'task.completed', results: Legion::JSON.dump(result))
    check = { runner_class: 'Example::Source', function: 'produce', task_id: root.id, result: result }
    child = tasks[checker.check_subtasks(**check).fetch(:task_ids).first]
    payload = Legion::JSON.load(child[:payload])
    expect(payload[:options]).to include(verified)
    expect(payload[:options]).not_to have_key(:operation_owner)
    payload[:options][:principal_id] = 'user-2'
    child.update(payload: Legion::JSON.dump(payload))
    expect(checker.check_subtasks(**check)).to include(success: false, reason: :idempotency_conflict)
    expect(Legion::Extensions::Tasker::Runners::FetchDelayed.fetch(now: child[:created] + 6))
      .to include(success: false, dispatched: 0, reason: :parent_mismatch)
    expect(jobs).to be_empty
  end

  it 'rejects caller routing, identity and binding overrides before any write' do
    count = tasks.count
    context = fields.fetch(:context)
    [{ source: 'api' }, { local_operation: false }, { chain_id: binding[:chain_id] }, { tenant_id: 'other' },
     { entry_binding: binding.merge(chain_id: 999) }, { entry_binding: binding.merge(tenant_id: 'other'), tenant_id: 'other' },
     { entry_binding: binding.merge(scope_ref: 'other') }, { principal_id: 'invented' }].each do |changes|
      expect(manager.submit_local_root(**fields, context: context.merge(changes))).to include(success: false, created: false)
    end
    expect(manager.submit_local_root(**fields, idempotency_key: 'caller')).to include(success: false)
    expect(manager.submit_local_root(**fields, chain_id: 9)).to include(success: false)
    [{ 'tenant_id' => 'other' }, { chain_id: 9 }, { entry_binding: binding }, { parent_id: 1 }].each do |changes|
      expect(manager.submit_local_root(**fields, args: args.merge(changes))).to include(success: false)
    end
    expect(tasks.count).to eq(count)
    expect(jobs).to be_empty
  end

  it 'cannot admit a guessed origin or fall back to broker delivery when Host is missing' do
    count = tasks.count
    allow(ingress).to receive(:with_admission).and_return({ success: false, reason: :origin_unavailable })
    expect(manager.submit_local_root(**fields)).to include(success: false, reason: :origin_unavailable)
    hide_const('Legion::Ingress')
    expect(manager.submit_local_root(**fields)).to include(success: false, reason: :local_dispatch_unavailable)
    expect(tasks.count).to eq(count)
    expect(jobs).to be_empty
  end

  it 'rejects a changed graph or a missing active entry edge' do
    request = fields
    count = tasks.count
    fixture[:relationship].update(active: false)
    expect(manager.submit_local_root(**request)).to include(success: false, created: false, reason: :graph_revision_mismatch)
    binding[:graph_revision] = manager.graph_revision(chain_id: binding[:chain_id], tenant_id: tenant)[:graph_revision]
    expect(manager.submit_local_root(**fields)).to include(success: false, created: false, reason: :graph_revision_unavailable)
    fixture[:chain].update(active: false)
    expect(manager.submit_local_root(**fields)).to include(success: false, created: false, reason: :graph_revision_unavailable)
    expect(tasks.count).to eq(count)
    expect(jobs).to be_empty
  end

  it 'requires an active registered source in the owner tenant' do
    count = tasks.count
    fixture[:trigger].update(active: false)
    expect(manager.submit_local_root(**fields)).to include(success: false, created: false, reason: :graph_revision_unavailable)
    fixture[:trigger].update(active: true, tenant_id: 'different-tenant')
    binding[:graph_revision] = manager.graph_revision(chain_id: binding[:chain_id], tenant_id: tenant)[:graph_revision]
    expect(manager.submit_local_root(**fields)).to include(success: false, created: false, reason: :graph_revision_unavailable)
    expect(tasks.count).to eq(count)
    expect(jobs).to be_empty
  end

  it 'conditions actual insertion on unchanged saved relationship membership' do
    count = tasks.count
    allow(tasks).to receive(:create_bound).and_wrap_original do |create, **input|
      fixture[:relationship].update(options: '{}')
      create.call(**input)
    end
    expect(manager.submit_local_root(**fields)).to include(success: false, created: false, reason: :admission_precondition_failed)
    expect(tasks.count).to eq(count)
    expect(jobs).to be_empty
  end

  it 'refuses changed input and fleet reuse of a retained local identity' do
    original = manager.submit_local_root(**fields)
    read = fields.except(:context).merge(tenant_id: tenant, entry_binding: binding)
    expect(manager.submission(**read)).to include(found: true, task_id: original[:task_id], published: false)
    expect(manager.submit(**fields)).to include(created: false, reason: :idempotency_conflict)
    expect(manager.submission(**read, args: args.merge(request_ref: 'other'))).to include(found: false, reason: :idempotency_conflict)
    expect(Legion::Extensions::Tasker::Runners::Updater.claim_execution(task_id: original[:task_id], function_id: fields[:function_id],
                                                                        args: args, context: { tenant_id: tenant })).to include(may_execute: false)
    expect(jobs.size).to eq(1)
  end

  it 'returns the retained identity if another submit wins between the lookup and guarded insertion' do
    request = fields
    initial = tasks.count
    winner = nil
    allow(tasks).to receive(:create_bound).and_wrap_original do |create, **input|
      allow(tasks).to receive(:create_bound).and_call_original
      winner = manager.submit_local_root(**request)
      create.call(**input)
    end
    replay = manager.submit_local_root(**request)
    expect(winner).to include(created: true, scheduled: true)
    expect(replay).to include(created: false, task_id: winner[:task_id])
    expect(replay).not_to have_key(:scheduled)
    expect(jobs.size).to eq(1)
    expect(tasks.count).to eq(initial + 1)
  end

  it 'retains an uncertain pool handoff without claiming acceptance or scheduling twice' do
    allow(Legion::Dispatch).to receive(:submit).and_return(nil)
    receipt = manager.submit_local_root(**fields)
    expect(receipt).to include(success: false, created: true, reason: :local_dispatch_unknown)
    replay = manager.submit_local_root(**fields)
    expect(replay).to include(created: false, task_id: receipt[:task_id], published: false)
    expect(replay).not_to have_key(:scheduled)
    expect(Legion::Dispatch).to have_received(:submit).once
  end

  it 'rechecks cancellation after scheduling, retaining the original task without resubmission' do
    receipt = manager.submit_local_root(**fields)
    tasks[receipt[:task_id]].update(cancelled_at: Time.now)
    jobs.shift.call
    expect(manager.submit_local_root(**fields)).to include(created: false, task_id: receipt[:task_id])
    expect(ingress).not_to have_received(:run_admitted_local_root)
    expect(jobs).to be_empty
  end

  it 'revalidates the active graph in the local pool before handing work to Host' do
    manager.submit_local_root(**fields)
    fixture[:relationship].update(delay: 5)
    expect { jobs.shift.call }.to raise_error(Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch) { |error|
      expect(error.reason).to eq(:graph_revision_mismatch)
    }
    expect(ingress).not_to have_received(:run_admitted_local_root)
  end

  it 'retains a rejected root without passing it to the delayed child reader' do
    allow(Legion::Dispatch).to receive(:submit).and_return(false)
    receipt = manager.submit_local_root(**fields)
    expect(receipt).to include(success: false, created: true, status: 'task.blocked', reason: :local_dispatch_rejected)
    expect(manager.submit_local_root(**fields)).to include(success: false, created: false, task_id: receipt[:task_id])
    expect(Legion::Dispatch).to have_received(:submit).once
  end

  context 'with a tenant and a local-only source' do
    let(:tenant) { 'tenant-a' }

    it 'uses a real local pool and keeps the saved fleet child on its registered route' do
      fixture[:trigger].update(remote_invocable: false)
      fixture[:relationship].update(options: '{}', engine: nil, transformation: nil)
      admission.merge!(principal_id: 'user-1', principal_type: 'human', principal_source: 'jwt', principal_authenticated: true)
      received = bind_task_receiver(exchange: 'example', tenant_id: tenant)
      opened = Queue.new
      allow(ingress).to receive(:run_admitted_local_root) { |**input| opened << input }
      allow(Legion::Dispatch).to receive(:submit).and_call_original
      receipt = manager.submit_local_root(**fields)
      root = tasks[receipt.fetch(:task_id)]
      expect(opened.pop(timeout: 5)).to eq(task_id: root.id, args: args)
      expect(root[:tenant_id]).to eq(tenant)
      expect(received).to be_empty
      result = { value: 'ready' }
      root.update(status: 'task.completed', results: Legion::JSON.dump(result))
      check = { task_id: root.id, runner_class: 'Example::Source', function: 'produce', tenant_id: tenant, result: result }
      outcome = checker.check_subtasks(**check)
      expect(outcome).to include(success: true, created: 1)
      delivery = received.pop(timeout: 2)
      expect(delivery).to include(task_id: outcome[:task_ids].first, function_id: fixture[:action].id, args: result)
      expect(delivery.keys & %i[operation_owner principal_source principal_authenticated]).to be_empty
      fleet = Legion::JSON.load(tasks[outcome[:task_ids].first][:payload])[:options]
      expect(fleet).to include(principal_id: 'user-1', principal_type: 'human')
      expect(fleet.keys & %i[operation_owner principal_source principal_authenticated]).to be_empty
      expect(Legion::Dispatch).to have_received(:submit).once
    ensure
      Legion::Dispatch.reset!
    end
  end
end

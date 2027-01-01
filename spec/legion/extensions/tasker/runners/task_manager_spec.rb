# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'legion/extensions/tasker/runners/task_manager'

RSpec.describe Legion::Extensions::Tasker::Runners::TaskManager do
  subject(:runner) { described_class }

  context 'with an installed named graph' do
    let(:fixture) { seed_bound_graph }

    it 'projects one fixed next action from the original graph without choosing ambiguous edges' do
      chain = fixture[:chain]
      binding = { chain_id: chain.id, chain_name: chain[:name], root_function_id: fixture[:trigger].id,
                  scope_kind: 'application', scope_ref: 'example', tenant_id: 'tenant',
                  graph_revision: runner.graph_revision(chain_id: chain.id, tenant_id: 'tenant').fetch(:graph_revision) }
      task = Legion::Data::Model::Task[fixture[:parent][:id]]
      task.update(tenant_id: 'tenant', payload: Legion::JSON.dump({ entry_binding: binding }))
      count = Legion::Data::Model::Task.count
      fields = { task_id: task.id, function_id: fixture[:action].id }
      result = runner.next_assignment(**fields)
      expect(result).to include(success: true, task_id: task.id, chain_id: chain.id, entry_binding: binding)
      expect(result[:relationship]).to include(relationship_id: fixture[:relationship].id, function_id: fixture[:action].id,
                                               trigger_id: fixture[:trigger].id, runner_routing_key: 'example.target.consume')
      Legion::Data::Model::Relationship.create(chain_id: chain.id, trigger_id: fixture[:trigger].id, action_id: fixture[:action].id)
      expect(runner.next_assignment(**fields)).to include(success: false, reason: :graph_revision_mismatch)
      binding[:graph_revision] = runner.graph_revision(chain_id: chain.id, tenant_id: 'tenant').fetch(:graph_revision)
      task.update(payload: Legion::JSON.dump({ entry_binding: binding }))
      expect(runner.next_assignment(**fields)).to include(success: false, reason: :next_assignment_ambiguous)
      expect(runner.next_assignment(**fields, relationship_id: fixture[:relationship].id)).to include(success: true)
      fixture[:action].update(remote_invocable: false)
      binding[:graph_revision] = runner.graph_revision(chain_id: chain.id, tenant_id: 'tenant').fetch(:graph_revision)
      task.update(payload: Legion::JSON.dump({ entry_binding: binding }))
      expect(runner.next_assignment(**fields)).to include(success: false, reason: :next_assignment_unavailable)
      expect(Legion::Data::Model::Task.count).to eq(count)
      expect(task.refresh[:status]).to eq('task.completed')
    end

    it 'commits complete membership and endpoint eligibility without using timestamps' do
      chain_id = fixture[:chain].id
      first = runner.graph_revision(chain_id: chain_id, tenant_id: 'tenant')
      expect(first).to include(success: true, graph_revision: a_string_matching(/\A[0-9a-f]{64}\z/))
      fixture[:relationship].update(updated: Time.now)
      expect(runner.graph_revision(chain_id: chain_id, tenant_id: 'tenant')).to eq(first)
      fixture[:relationship].update(options: Legion::JSON.dump({ threshold: 0.25 }))
      changed = runner.graph_revision(chain_id: chain_id, tenant_id: 'tenant')
      expect(changed[:graph_revision]).not_to eq(first[:graph_revision])
      fixture[:relationship].update(active: false)
      disabled = runner.graph_revision(chain_id: chain_id, tenant_id: 'tenant')
      expect(disabled[:graph_revision]).not_to eq(changed[:graph_revision])
      fixture[:action].runner.update(routing_key: 'example.reloaded')
      expect(runner.graph_revision(chain_id: chain_id, tenant_id: 'tenant')[:graph_revision]).not_to eq(disabled[:graph_revision])
    end

    it 'refuses an ambiguous or inactive chain without affecting ordinary lookup' do
      chain = fixture[:chain]
      Legion::Data::Model::Chain.create(name: chain[:name])
      expect(runner.graph_revision(chain_id: chain.id, tenant_id: 'tenant')).to include(success: false, reason: :graph_revision_unavailable)
      expect(runner.find_subtasks(trigger_id: fixture[:trigger].id)).not_to be_empty
      Legion::Data::Model::Chain.exclude(id: chain.id).delete
      chain.update(active: false)
      expect(runner.find_subtasks(trigger_id: fixture[:trigger].id, chain_id: chain.id)).to be_empty
      expect(runner.find_subtasks(trigger_id: fixture[:trigger].id)).not_to be_empty
    end

    it 'retains the original binding beside canonical dispatch in native task persistence' do
      binding = { chain_id: fixture[:chain].id, chain_name: fixture[:chain][:name], root_function_id: fixture[:trigger].id,
                  scope_kind: 'application', scope_ref: 'example', tenant_id: 'tenant',
                  graph_revision: runner.graph_revision(chain_id: fixture[:chain].id, tenant_id: 'tenant').fetch(:graph_revision) }
      canonical = { message_type: 'dynamic', options: { function_id: fixture[:trigger].id, args: { value: 1 } } }
      result = runner.generate_task_id(function_id: fixture[:trigger].id, args: { value: 1 }, payload: canonical,
                                       chain_id: fixture[:chain].id, tenant_id: 'tenant', entry_binding: binding)
      stored = Legion::Data::Model::Task[result.fetch(:task_id)]
      payload = Legion::JSON.load(stored[:payload])
      expect(payload).to include(message_type: canonical[:message_type], entry_binding: binding)
      expect(payload[:options]).to include(canonical[:options].merge(chain_id: fixture[:chain].id, tenant_id: 'tenant'))
      expect(stored[:tenant_id]).to eq('tenant')
    end

    it 'finds an original completed submission across changed controls without claiming or sending' do
      binding = { chain_id: fixture[:chain].id, chain_name: fixture[:chain][:name], root_function_id: fixture[:trigger].id,
                  scope_kind: 'application', scope_ref: 'example', tenant_id: 'tenant',
                  graph_revision: runner.graph_revision(chain_id: fixture[:chain].id, tenant_id: 'tenant').fetch(:graph_revision) }
      key = Legion::Data::Model::Task.idempotency_key_for({ tasker: 'original', function_id: fixture[:trigger].id, tenant_id: 'tenant' })
      task = Legion::Data::Model::Task.create(function_id: fixture[:trigger].id, tenant_id: 'tenant', status: 'task.completed',
                                              idempotency_key: key, function_args: Legion::JSON.dump({ value: 1 }))
      options = { task_id: task.id, function_id: fixture[:trigger].id, function: 'produce', runner_class: 'Example::Source',
                  runner_routing_key: 'example.source.produce', routing_key: 'example.source.produce', exchange: 'example',
                  args: { value: 1 }, tenant_id: 'tenant', chain_id: fixture[:chain].id,
                  message_id: 'original-message', correlation_id: 'original-correlation' }
      task.update(payload: Legion::JSON.dump({ message_type: Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic),
                                              options: options, entry_binding: binding }))
      fixture[:chain].update(active: false)
      fields = { function_id: fixture[:trigger].id, tenant_id: 'tenant', idempotency_key: 'original', args: { value: 1 }, entry_binding: binding }
      expect(runner.submission(**fields)).to include(success: false, found: true, task_id: task.id, status: 'task.completed',
                                                     published: nil, publication_status: :unknown, reason: :publication_unknown)
      retained = options.slice(:message_id, :correlation_id, :exchange, :routing_key).merge(accepted: true, status: 'accepted')
      payload = Legion::JSON.load(task[:payload])
      task.update(payload: Legion::JSON.dump(payload.merge(publication: retained.merge(message_id: 'unrelated'))))
      expect(runner.submission(**fields)).to include(published: nil, publication_status: :unknown)
      task.update(payload: Legion::JSON.dump(payload.merge(publication: retained)))
      expect(runner.submission(**fields)).to include(success: true, found: true, task_id: task.id, published: true, publication_status: :confirmed)
      context = { tenant_id: 'tenant', entry_binding: binding }
      expect(runner.submit(function_id: fixture[:trigger].id, args: { value: 1 }, context: context, idempotency_key: 'original'))
        .to include(success: true, created: false, task_id: task.id, published: true, publication_status: :confirmed)
      expect(runner.submission(**fields, args: { value: 2 })).to include(success: false, reason: :idempotency_conflict)
      expect(runner.submission(**fields, tenant_id: 'other')).to include(success: false, found: false, reason: :submission_unavailable)
      expect(task.refresh[:status]).to eq('task.completed')
    end
  end

  context 'with first bound admission' do
    it 'adopts the original recorded native occurrence without replacing its ordinary key or task identity' do
      original = fields
      if Gem::Version.new(Legion::Data::VERSION) < Gem::Version.new('1.11.28')
        expect(runner.submit(**original)).to include(reason: :chain_admission_unavailable)
        next
      end
      models = load_scheduler_models
      now = Time.at(Time.now.to_i)
      schedule = models::Schedule.create(function_id: fixture[:trigger].id, name: 'example-schedule', interval: 60, definition_version: 1)
      task = Legion::Data::Model::Task.create(function_id: fixture[:trigger].id, status: 'task.queued', tenant_id: 'tenant',
                                              function_args: Legion::JSON.dump({ value: 1 }), idempotency_key: 'scheduler-original')
      occurrence = models::ScheduleOccurrence.create(schedule_id: schedule.id, scheduled_at: now, recorded_at: now, task_id: task.id,
                                                     occurrence_key: "schedule:#{schedule.id}:1:#{now.getutc.iso8601(6)}",
                                                     status: Legion::Extensions::Scheduler::OCCURRENCE_STATUSES.fetch(:recorded))
      context = { source: 'scheduler', tenant_id: 'tenant', entry_binding: binding, task_id: task.id, schedule_id: schedule.id,
                  occurrence_id: occurrence.id, definition_version: 1 }
      options = context.except(:entry_binding).merge(function_id: fixture[:trigger].id, function: 'produce', runner_class: 'Example::Source',
                                                     chain_id: binding[:chain_id],
                                                     runner_routing_key: 'example.source.produce', routing_key: 'example.source.produce',
                                                     exchange: 'example', args: { value: 1 })
      task.update(payload: Legion::JSON.dump({ message_type: 'dynamic', options: options, entry_binding: binding }))
      received = bind_task_receiver(exchange: 'example')
      count = Legion::Data::Model::Task.count
      result = runner.submit(function_id: fixture[:trigger].id, args: { value: 1 }, context: context, idempotency_key: 'occurrence-original')
      expect(result).to include(task_id: task.id, created: false, published: nil, publication_status: :unknown)
      expect(received.pop(timeout: 1)).to include(task_id: task.id, args: { value: 1 })
      expect(task.refresh[:idempotency_key]).to eq('scheduler-original')
      expect(task[:bound_submission_key]).not_to be_nil
      expect(Legion::Data::Model::Task.count).to eq(count)
      expect(runner.submit(function_id: fixture[:trigger].id, args: { value: 1 }, context: context, idempotency_key: 'occurrence-original'))
        .to include(task_id: task.id, created: false, publication_status: :unknown)
      expect(received).to be_empty
    end

    let(:fixture) { seed_bound_graph }
    let(:binding) do
      { chain_id: fixture[:chain].id, chain_name: fixture[:chain][:name], root_function_id: fixture[:trigger].id,
        scope_kind: 'application', scope_ref: 'example', tenant_id: 'tenant',
        graph_revision: runner.graph_revision(chain_id: fixture[:chain].id, tenant_id: 'tenant').fetch(:graph_revision) }
    end
    let(:fields) do
      { function_id: fixture[:trigger].id, args: { value: 1 }, context: { entry_binding: binding, tenant_id: 'tenant', source: 'example' },
        idempotency_key: 'original-admission' }
    end

    it 'holds unsupported storage or sends one guarded root without false local confirmation credit' do
      received = bind_task_receiver(exchange: 'example')
      original = fields
      count = Legion::Data::Model::Task.count
      result = runner.submit(**original)
      unless Gem::Version.new(Legion::Data::VERSION) >= Gem::Version.new('1.11.28') && Legion::Data::Model::Task.respond_to?(:create_bound)
        expect(result).to include(success: false, created: false, reason: :chain_admission_unavailable)
        expect(Legion::Data::Model::Task.count).to eq(count)
        expect(received).to be_empty
        next
      end

      expect(result).to include(created: true, published: nil, publication_status: :unknown, reason: :publication_unknown)
      task = Legion::Data::Model::Task[result.fetch(:task_id)]
      expect(received.pop(timeout: 1)).to include(task_id: task.id, args: { value: 1 }, function_id: fixture[:trigger].id)
      expect(Legion::JSON.load(task[:payload])).to include(entry_binding: binding)
      expect(runner.submit(**fields)).to include(created: false, task_id: task.id, published: nil, publication_status: :unknown)
      expect(Legion::Data::Model::Task.count).to eq(count + 1)
      expect(received).to be_empty
    end

    it 'refuses a changed graph before new root creation' do
      original = fields
      fixture[:relationship].update(conditions: '{"all":[]}')
      count = Legion::Data::Model::Task.count
      expect(runner.submit(**original)).to include(success: false, created: false, reason: :graph_revision_mismatch)
      expect(Legion::Data::Model::Task.count).to eq(count)
    end

    it 'retains a native payload preparation refusal without entering the publisher or retrying' do
      original = fields
      if Gem::Version.new(Legion::Data::VERSION) < Gem::Version.new('1.11.28')
        expect(runner.submit(**original)).to include(reason: :chain_admission_unavailable)
        next
      end
      expect(Legion::Transport::Publisher).not_to receive(:publish)
      Legion::Settings.with_overlay(transport: { max_payload_bytes: 1 }) do
        expect { runner.submit(**original) }.to raise_error(Legion::Transport::PayloadTooLarge)
      end
      expect(runner.submit(**original)).to include(created: false, published: false, publication_status: :not_published,
                                                   reason: :payload_too_large)
    end

    it 'retains a native confirmation timeout without another send on replay' do
      original = fields
      if Gem::Version.new(Legion::Data::VERSION) < Gem::Version.new('1.11.28')
        expect(runner.submit(**original)).to include(reason: :chain_admission_unavailable)
        next
      end
      allow(Legion::Transport::Publisher).to receive(:publish).and_return(accepted: false, status: :confirm_timeout)
      expect { runner.submit(**original) }.to raise_error(Legion::Transport::PublishRejected)
      result = runner.submit(**original)
      expect(result).to include(created: false, published: nil, publication_status: :unknown)
      expect(Legion::Data::Model::Task[result[:task_id]][:status]).to eq('task.queued')
      expect(Legion::Transport::Publisher).to have_received(:publish).once
    end

    it 'retains a correlated native nack as definite nonpublication without duplicate retry' do
      original = fields
      if Gem::Version.new(Legion::Data::VERSION) < Gem::Version.new('1.11.28')
        expect(runner.submit(**original)).to include(reason: :chain_admission_unavailable)
        next
      end
      allow(Legion::Transport::Publisher).to receive(:publish) do |exchange:, envelope:, **|
        envelope.slice(:message_id, :correlation_id, :routing_key).merge(exchange: exchange.name, accepted: false, status: :nacked)
      end
      expect { runner.submit(**original) }.to raise_error(Legion::Transport::PublishRejected)
      expect(runner.submit(**original)).to include(created: false, published: false, publication_status: :not_published)
      expect(Legion::Transport::Publisher).to have_received(:publish).once
    end

    it 'uses the real same-statement graph predicate when membership changes at insertion' do
      original = fields
      if Gem::Version.new(Legion::Data::VERSION) < Gem::Version.new('1.11.28')
        expect(runner.submit(**original)).to include(reason: :chain_admission_unavailable)
        next
      end
      count = Legion::Data::Model::Task.count
      allow(Legion::Data::Model::Task).to receive(:create_bound).and_wrap_original do |create, **input|
        Legion::Data::Model::Relationship.create(chain_id: fixture[:chain].id, trigger_id: fixture[:trigger].id,
                                                 action_id: fixture[:action].id, active: false)
        create.call(**input)
      end
      expect(runner.submit(**original)).to include(success: false, created: false, reason: :admission_precondition_failed)
      expect(Legion::Data::Model::Task.count).to eq(count)
    end
  end

  it 'loads native settings in a fresh standalone process without host injection' do
    source = <<~RUBY
      require 'legion/settings'
      Legion::Settings.loader = Legion::Settings::Loader.new
      require 'legion/extensions/tasker/runners/task_manager'
      abort 'missing native tasker settings' unless Legion::Extensions::Tasker::Runners::TaskManager.settings[:delayed_batch_size] == 100
    RUBY
    _stdout, stderr, status = Open3.capture3('bundle', 'exec', 'ruby', '-Ilib', '-e', source)
    expect(status.success?).to be(true), stderr
  end

  it 'uses the actual optional host definitions when they load before the runner' do
    source = <<~RUBY
      require 'legion/settings'
      Legion::Settings.loader = Legion::Settings::Loader.new
      require 'legion/extensions/definitions'
      require 'legion/extensions/tasker/runners/task_manager'
      manager = Legion::Extensions::Tasker::Runners::TaskManager
      %i[submit graph_revision submission].each do |name|
        abort "missing actual definition for \#{name}" unless manager.definition_for(name).is_a?(Hash)
        abort "missing public instance method for \#{name}" unless manager.public_instance_methods(false).include?(name)
      end
    RUBY
    _stdout, stderr, status = Open3.capture3('bundle', 'exec', 'ruby', '-Ilib', '-e', source)
    expect(status.success?).to be(true), stderr
  end

  it 'keeps task persistence callable by the subscription without registering another job' do
    registered = runner.public_instance_methods(false) | runner.methods(false)
    expect(registered).to include(:purge_old, :expire_queued)
    expect(registered).not_to include(:generate_task_id, :next_assignment)
    expect(runner.instance_methods(false)).not_to include(:generate_task_id)
    expect(runner.method(:generate_task_id).owner).to be(Legion::Extensions::Tasker::Helpers::TaskPersistence)
    receipt = runner.generate_task_id(function_id: nil, args: '{"fixture":true}', delay: 0.25)
    row = Legion::Data::Model::Task[receipt.fetch(:task_id)]
    expect(row.values).to include(task_delay: 1, function_args: '{"fixture":true}')
  end

  it 'preserves serialized inputs for an including caller after the host adds its own task helper' do
    host = Module.new do
      def generate_task_id(**)
        raise 'unexpected host helper'
      end
    end
    manager = runner.dup
    manager.include(host)
    client = Class.new { include manager }.new
    payload = Legion::JSON.dump({ fixture: true })
    receipt = client.generate_task_id(function_id: nil, task_delay: 2, payload: payload, args: payload)
    row = Legion::Data::Model::Task[receipt.fetch(:task_id)]
    expect(row.values).to include(task_delay: 2, payload: payload, function_args: payload)
  end

  it 'retains the original age units in days for purging and hours for queued expiry' do
    now = Time.now
    old = Legion::Data::Model::Task.create(created: now - (3 * 86_400), status: 'task.completed')
    recent = Legion::Data::Model::Task.create(created: now - 86_400, status: 'task.completed')
    stale = Legion::Data::Model::Task.create(created: now - 10_800, status: 'task.queued')
    fresh = Legion::Data::Model::Task.create(created: now - 5400, status: 'task.queued')
    expect(runner.purge_old(age: 2, now: now)).to include(deleted: 1)
    expect(Legion::Data::Model::Task[old.id]).to be_nil
    expect(recent.refresh[:status]).to eq('task.completed')
    expect(runner.expire_queued(age: 2, now: now)).to include(expired: 1)
    expect(stale.refresh[:status]).to eq('task.expired')
    expect(fresh.refresh[:status]).to eq('task.queued')
  end

  it 'limits wildcard cleanup to terminal records even for the old age keyword' do
    now = Time.now
    active = Legion::Data::Model::Task.create(created: now - (3 * 86_400), status: 'task.running')
    Legion::Data::Model::Task.create(created: now - (3 * 86_400), status: 'task.failed')
    expect(runner.purge_old(age: 1, status: '*', now: now)).to include(deleted: 1)
    expect(active.refresh[:status]).to eq('task.running')
  end

  [%i[schedule_logs], %i[schedule_occurrences], %i[schedule_logs schedule_occurrences]].each do |tables|
    it "excludes #{tables.join(' and ')} references before applying the purge limit" do
      now = Time.now
      referenced = tables.map do |table|
        task = Legion::Data::Model::Task.create(status: 'task.completed', created: now - 7200)
        migrate_tasker_fixture(name: table.to_s)
        task.id
      end
      eligible = Legion::Data::Model::Task.create(status: 'task.completed', created: now - 5400)
      later = Legion::Data::Model::Task.create(status: 'task.completed', created: now - 4800)

      expect(runner.purge_old(age_seconds: 3600, limit: 1, now: now)).to include(deleted: 1)
      expect(Legion::Data::Model::Task[eligible.id]).to be_nil
      expect(Legion::Data::Model::Task.where(id: referenced).count).to eq(referenced.size)
      expect(later.refresh[:status]).to eq('task.completed')
    end
  end

  it 'stores the CLI delay in seconds' do
    result = runner.generate_task_id(function_id: nil, status: 'task.delayed', args: { message: 'later' }, delay: 30)
    expect(Legion::Data::Model::Task[result[:task_id]][:task_delay]).to eq(30)
  end

  it 'creates one task with serialized arguments and payload' do
    result = nil
    expect do
      result = runner.generate_task_id(function_id: nil, args: { value: 42 }, payload: { source: 'message' })
    end.to change(Legion::Data::Model::Task, :count).by(1)
    task = Legion::Data::Model::Task[result[:task_id]]
    expect(result).to include(success: true, task_id: task.id)
    expect(Legion::JSON.load(task[:function_args])).to eq(value: 42)
    expect(Legion::JSON.load(task[:payload])).to eq(source: 'message')
  end

  it 'preserves already serialized arguments and payload without encoding them twice' do
    result = runner.generate_task_id(function_id: nil, args: '{"value":42}', payload: '{"source":"message"}')
    task = Legion::Data::Model::Task[result[:task_id]]
    expect(Legion::JSON.load(task[:function_args])).to eq(value: 42)
    expect(Legion::JSON.load(task[:payload])).to eq(source: 'message')
  end

  it 'propagates database insert failures to the persistence consumer' do
    migrate_tasker_fixture(name: 'reject_task_insert')
    expect { runner.generate_task_id(function_id: nil) }.to raise_error(Sequel::DatabaseError, /task write rejected/)
  end

  it 'expires only aged queued work and leaves completed and fresh tasks intact' do
    aged = Time.now - 7200
    queued = Legion::Data::Model::Task.create(created: aged, status: 'transformer.queued')
    complete = Legion::Data::Model::Task.create(created: aged, status: 'task.completed')
    fresh = Legion::Data::Model::Task.create(status: 'task.queued')

    expect(runner.expire_queued).to include(expired: 1)
    expect(queued.refresh[:status]).to eq('task.expired')
    expect(complete.refresh[:status]).to eq('task.completed')
    expect(fresh.refresh[:status]).to eq('task.queued')
  end

  it 'does not expire a task that completes after queued work is selected' do
    first = Legion::Data::Model::Task.create(created: Time.now - 7200, status: 'task.queued')
    second = Legion::Data::Model::Task.create(created: Time.now - 7200, status: 'task.queued')
    migrate_tasker_fixture(name: 'expiry_race')
    expect(runner.expire_queued).to include(expired: 1, cancelled: 0)
    expect(first.refresh[:status]).to eq('task.expired')
    expect(second.refresh[:status]).to eq('task.completed')
  end

  it 'purges aged terminal tasks without removing active or recent work' do
    aged = Time.now - 7200
    deleted = Legion::Data::Model::Task.create(created: aged, status: 'task.completed')
    active = Legion::Data::Model::Task.create(created: aged, status: 'task.running')
    recent = Legion::Data::Model::Task.create(status: 'task.completed')

    expect(runner.purge_old(age_seconds: 3600)).to include(deleted: 1)
    expect(Legion::Data::Model::Task[deleted.id]).to be_nil
    expect(Legion::Data::Model::Task[active.id]).not_to be_nil
    expect(Legion::Data::Model::Task[recent.id]).not_to be_nil
    expect { runner.purge_old(status: 'task.running') }.to raise_error(ArgumentError, /terminal/)
  end
end

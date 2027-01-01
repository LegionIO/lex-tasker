# frozen_string_literal: true

require 'bundler/setup'
require 'simplecov'
SimpleCov.start do
  add_filter '/spec/'
end

ENV['LEGION_MODE'] = 'lite'
require 'legion/logging'
Legion::Logging.setup(level: 'fatal', log_file: File::NULL, log_stdout: false, async: false)
require 'legion/settings'
Legion::Settings.loader = Legion::Settings::Loader.new
require 'legion/data'
require 'legion/transport'
require 'legion/transport/connection'
Legion::Transport::Connection.setup
require 'concurrent'
require 'legion/extensions/helpers/lex'
require 'legion/extensions/actors/every'
require 'legion/extensions/actors/subscription'
require 'legion/extensions/tasker'
require 'timeout'
require 'tmpdir'

module TaskerDatabaseExamples
  def migrate_tasker_fixture(name:, **)
    path = File.expand_path("fixtures/migrations/#{name}", __dir__)
    Legion::Data::Migration.migrate_extension(path: path, namespace: "Legion::Extensions::TaskerSpec::#{name}", name: "tasker_spec_#{name}")
  end

  def seed_relationship(**attributes)
    extension = Legion::Data::Model::Extension.create(name: 'example', namespace: 'Example', exchange: 'example')
    source = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'source', queue: 'source', namespace: 'Example::Source')
    target = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'target', queue: 'target', namespace: 'Example::Target')
    trigger = Legion::Data::Model::Function.create(runner_id: source.id, name: 'produce')
    action = Legion::Data::Model::Function.create(runner_id: target.id, name: 'consume')
    relationship = Legion::Data::Model::Relationship.create({ trigger_id: trigger.id, action_id: action.id, allow_new_chains: true }.merge(attributes))
    parent = Legion::Data::Model::Task.create(function_id: trigger.id, status: 'task.completed').values
    { relationship: relationship, parent: parent, trigger: trigger, action: action }
  end

  def completion_options(fixture:, **overrides)
    { runner_class: 'Example::Source', function: 'produce', task_id: fixture[:parent][:id],
      args: { original: 'input' }, results: { value: 42 }, principal_id: 'principal', principal_type: 'service',
      tenant_id: 'tenant', correlation_id: 'correlation', chain_id: 9, schema: { value: 'integer' },
      engine_options: { strict: true } }.merge(overrides)
  end

  def seed_bound_graph(**attributes)
    chain = Legion::Data::Model::Chain.create(name: 'example.workflow')
    seed_relationship(chain_id: chain.id, allow_new_chains: false, **attributes).merge(chain: chain)
  end

  def bind_task_receiver(exchange:, tenant_id: 'tenant', **)
    declaration = Legion::Transport::Exchange.declaration(name: exchange, tenant_id: tenant_id)
    channel = Legion::Transport::Connection.channel
    queue = channel.queue_declare_without_recording_topology("tasker-spec-#{SecureRandom.uuid}")
    queue.bind(declaration[:name], routing_key: '#')
    (@tasker_queues ||= []) << queue
    received = Queue.new
    queue.subscribe(manual_ack: false) { |_delivery, _properties, body| received << Legion::JSON.load(body) }
    received
  end
end

RSpec.configure do |config|
  config.example_status_persistence_file_path = '.rspec_status'
  config.disable_monkey_patching!
  config.include TaskerDatabaseExamples
  config.expect_with(:rspec) { |expectations| expectations.syntax = :expect }
  config.before do
    Legion::Settings[:extensions][:tasker] = Legion::Extensions::Tasker.default_settings
  end
  config.around do |example|
    original = Legion::Settings.loader.settings[:data]
    Legion::Data.shutdown
    Dir.mktmpdir('tasker-spec-') do |directory|
      Legion::Settings.loader.settings[:data] = Legion::Data::Settings.default.merge(
        adapter: 'sqlite', creds: { database: File.join(directory, 'shared.sqlite') }, connected: false,
        dev_mode: true, dev_fallback: false, cache: { auto_enable: false, static_cache: false, ttl: 60 }, local: { enabled: false }
      )
      Legion::Data.setup_global
      raise 'native shared Data setup did not connect' unless Legion::Settings[:data][:connected]

      Legion::Settings.with_overlay(transport: { messages: { encrypt: false } }) do
        example.run
      end
    ensure
      Legion::Data.shutdown
    end
  ensure
    Legion::Settings.loader.settings[:data] = original
  end
  config.after { @tasker_queues&.each(&:delete) }
  config.after(:suite) { Legion::Transport::Connection.shutdown }
end

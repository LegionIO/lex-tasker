# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/client'
require 'legion/extensions/tasker/runners/task_manager'

RSpec.describe Legion::Extensions::Tasker::Client do
  it 'uses injected models for the original lookup names, including symbol functions and delayed routing metadata' do
    fixture = seed_relationship(delay: 30)
    task = Legion::Data::Model::Task.create(function_id: fixture[:action].id, relationship_id: fixture[:relationship].id, status: 'task.delayed')
    models = Module.new
    models.const_set(:Function, Class.new(Legion::Data::Model::Function))
    models.const_set(:Relationship, Legion::Data::Model::Relationship)
    models.const_set(:Task, Legion::Data::Model::Task)
    expect(models::Function).to receive(:join).and_call_original
    client = described_class.new(data_model: models)
    expect(client.models_class).to eq(models)
    expect(described_class.new.models_class).to eq(Legion::Data::Model)
    expect(client.settings.fetch(:options)).to eq({})
    trigger = client.find_trigger(runner_class: 'Example::Source', function: :produce)
    expect(trigger).to include(function_id: fixture[:trigger].id, namespace: 'Example::Source')
    expect(client.find_subtasks(trigger_id: fixture[:trigger].id).first).to include(namespace: 'Example::Target')
    expect(client.find_delayed).to match([hash_including(id: task.id, relationship_delay: 30, function_name: 'consume',
                                                         runner_class: 'Example::Target', runner_routing_key: 'example.target.consume')])
  end

  it 'returns delayed task rows as plain hashes' do
    fixture = seed_relationship
    task = Legion::Data::Model::Task.create(function_id: fixture[:action].id, status: 'task.delayed')
    expect(described_class.new.tasker_find_delayed.to_a).to eq([task.values])
  end

  it 'preserves disabled queued recovery during client initialization and observes later policy changes' do
    now = Time.now
    task = Legion::Data::Model::Task.create(created: now - 7200, status: 'task.queued').values
    Legion::Settings[:extensions][:tasker][:housekeeping][:queued_statuses] = []
    described_class.new
    manager = Legion::Extensions::Tasker::Runners::TaskManager

    expect(manager.expire_queued(now: now)).to include(expired: 0)
    expect(Legion::Data::Model::Task[task[:id]][:status]).to eq('task.queued')

    Legion::Settings[:extensions][:tasker][:housekeeping][:queued_statuses] = [:queued]
    expect(manager.expire_queued(now: now)).to include(expired: 1)
    expect(Legion::Data::Model::Task[task[:id]][:status]).to eq('task.expired')
  end
end

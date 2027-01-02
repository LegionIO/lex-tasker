# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/client'

RSpec.describe Legion::Extensions::Tasker::Helpers::TaskFinder do
  subject(:client) { Legion::Extensions::Tasker::Client.new }

  it 'normalizes real joined model instances into dispatchable hashes' do
    fixture = seed_relationship(engine: 'erb', transformation: '{}')
    trigger = client.tasker_find_trigger(runner_class: 'Example::Source', function: 'produce')
    relationships = client.tasker_find_subtasks(trigger_id: trigger[:function_id])

    expect(trigger).to eq(function_id: fixture[:trigger].id, runner_id: fixture[:trigger][:runner_id], namespace: 'Example::Source')
    expect(relationships.first).to be_a(Hash)
    expect(relationships.first).to include(relationship_id: fixture[:relationship].id, function_id: fixture[:action].id,
                                           runner_class: 'Example::Target', runner_routing_key: 'example.target.consume', engine: 'erb')
  end

  it 'restricts named lookup to an unambiguous active chain and active edge' do
    fixture = seed_bound_graph
    chain = fixture[:chain]
    fields = { trigger_id: fixture[:trigger].id, chain_id: chain.id }
    expect(client.find_subtasks(**fields).map { |row| row[:relationship_id] }).to eq([fixture[:relationship].id])
    fixture[:relationship].update(status: 'inactive')
    expect(client.find_subtasks(**fields)).to be_empty
    fixture[:relationship].update(status: 'active')
    Legion::Data::Model::Chain.create(name: chain[:name])
    expect(client.find_subtasks(**fields)).to be_empty
  end

  it 'does not dispatch a disabled relationship or stale cached definition' do
    fixture = seed_relationship
    expect(client.tasker_find_subtasks(trigger_id: fixture[:trigger].id).map { |row| row[:relationship_id] }).to eq([fixture[:relationship].id])
    fixture[:relationship].update(active: false)
    expect(client.tasker_find_subtasks(trigger_id: fixture[:trigger].id)).to eq([])
  end
end

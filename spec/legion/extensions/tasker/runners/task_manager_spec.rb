# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'legion/extensions/tasker/runners/task_manager'

RSpec.describe Legion::Extensions::Tasker::Runners::TaskManager do
  subject(:runner) { described_class }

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

  it 'keeps task persistence callable by the subscription without registering another job' do
    registered = runner.public_instance_methods(false) | runner.methods(false)
    expect(registered).to include(:purge_old, :expire_queued)
    expect(registered).not_to include(:generate_task_id)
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
        rows = Legion::Data::Model::Task.where(id: task.id).select(:id, Sequel[:id].as(:task_id), :status, :created)
        TASKER_SPEC_DB.create_table(table, as: rows)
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
    TASKER_SPEC_DB.run("CREATE TRIGGER reject_task_insert BEFORE INSERT ON tasks BEGIN SELECT RAISE(FAIL, 'task write rejected'); END")
    expect { runner.generate_task_id(function_id: nil) }.to raise_error(Sequel::DatabaseError, /task write rejected/)
  ensure
    TASKER_SPEC_DB.run('DROP TRIGGER IF EXISTS reject_task_insert')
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
    TASKER_SPEC_DB.run("CREATE TRIGGER complete_selected AFTER UPDATE ON tasks WHEN NEW.id = #{first.id} AND NEW.status = 'task.expired' " \
                       "BEGIN UPDATE tasks SET status = 'task.completed' WHERE id = #{second.id}; END")
    expect(runner.expire_queued).to include(expired: 1, cancelled: 0)
    expect(first.refresh[:status]).to eq('task.expired')
    expect(second.refresh[:status]).to eq('task.completed')
  ensure
    TASKER_SPEC_DB.run('DROP TRIGGER IF EXISTS complete_selected')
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

# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/transport/queues/fetch_delayed'

RSpec.describe 'Tasker queue policy' do
  it 'supports legacy direct requires with the same queue and exchange classes' do
    require 'legion/extensions/tasker/transport/queues/task_log'
    require 'legion/extensions/tasker/transport/queues/task_mananger'
    require 'legion/extensions/tasker/transport/exchanges/task'
    expect(Legion::Extensions::Tasker::Transport::Queues::Log.allocate.queue_name).to eq('task.log')
    expect(Legion::Extensions::Tasker::Transport::Queues::TaskManager.allocate.queue_name).to eq('tasker.task_manager')
    expect(Legion::Extensions::Tasker::Transport::Exchanges::Tasker.allocate.exchange_name).to eq('task')
  end

  it 'allows operators to tune delayed wakeup retention independently of task retention' do
    Legion::Settings.with_overlay(extensions: { tasker: { transport: { fetch_delayed_ttl_ms: 2000 } } }) do
      queue = Legion::Extensions::Tasker::Transport::Queues::FetchDelayed.allocate
      expect(queue.queue_options[:arguments]).to include('x-message-ttl': 2000)
    end
  end
end

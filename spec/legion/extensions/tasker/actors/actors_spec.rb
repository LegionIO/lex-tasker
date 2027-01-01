# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'legion/extensions/tasker/actors/check_subtask'
require 'legion/extensions/tasker/actors/fetch_delayed'
require 'legion/extensions/tasker/actors/fetch_delayed_push'
require 'legion/extensions/tasker/actors/log'
require 'legion/extensions/tasker/actors/task_manager'
require 'legion/extensions/tasker/actors/updater'
require 'legion/extensions/tasker/runners/check_subtask'
require 'legion/extensions/tasker/runners/fetch_delayed'

RSpec.describe 'Tasker actor policy' do
  it 'loads the native published actor SDK without starting the host or loading model-provider code' do
    source = <<~RUBY
      require 'bundler/setup'
      require 'legion/logging'
      require 'legion/settings'
      require 'legion/data'
      require 'legion/transport'
      require 'concurrent'
      require 'legion/extensions/helpers/lex'
      require 'legion/extensions/actors/every'
      require 'legion/extensions/actors/subscription'
      require 'legion/extensions/tasker/actors/fetch_delayed_push'
      actor = Legion::Extensions::Tasker::Actor::FetchDelayedPush.allocate
      abort 'native actor inheritance missing' unless actor.is_a?(Legion::Extensions::Actors::Every)
      abort 'unexpected host boot' if $LOADED_FEATURES.any? { |path| path.end_with?('/legion/extensions/core.rb', '/legion/llm.rb') }
    RUBY
    _stdout, stderr, status = Open3.capture3('bundle', 'exec', 'ruby', '-Ilib', '-e', source)
    expect(status.success?).to be(true), stderr
  end

  it 'loads each subscription for direct dispatch without creating or chaining another task' do
    subscriptions = [
      Legion::Extensions::Tasker::Actor::CheckSubtask,
      Legion::Extensions::Tasker::Actor::FetchDelayed,
      Legion::Extensions::Tasker::Actor::Log,
      Legion::Extensions::Tasker::Actor::TaskManager,
      Legion::Extensions::Tasker::Actor::Updater
    ]
    subscriptions.each do |actor|
      expect(actor).to be < Legion::Extensions::Actors::Subscription
      expect(actor.allocate).to have_attributes(use_runner?: false, generate_task?: false, check_subtask?: false)
    end
  end

  it 'resolves the matching subscriptions and directs the wakeup timer to the delayed runner' do
    expect(Legion::Extensions::Tasker::Actor::CheckSubtask.allocate)
      .to have_attributes(runner_class: Legion::Extensions::Tasker::Runners::CheckSubtask, runner_function: 'check_subtasks')
    expect(Legion::Extensions::Tasker::Actor::FetchDelayed.allocate)
      .to have_attributes(runner_class: Legion::Extensions::Tasker::Runners::FetchDelayed, runner_function: 'fetch')
    expect(Legion::Extensions::Tasker::Actor::FetchDelayedPush.allocate)
      .to have_attributes(runner_class: Legion::Extensions::Tasker::Runners::FetchDelayed, runner_function: 'push')
  end

  it 'applies runtime overlays to each polling interval without restarting the actor' do
    delayed = Legion::Extensions::Tasker::Actor::FetchDelayedPush.allocate
    Legion::Settings.with_overlay(extensions: { tasker: { delayed_poll_interval_seconds: 7 } }) do
      expect(delayed.time).to eq(7)
    end
  end
end

# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/tasker/actors/check_subtask'
require 'legion/extensions/tasker/actors/fetch_delayed'
require 'legion/extensions/tasker/actors/fetch_delayed_push'
require 'legion/extensions/tasker/actors/log'
require 'legion/extensions/tasker/actors/task_manager'
require 'legion/extensions/tasker/actors/updater'

RSpec.describe 'Tasker actor policy' do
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

  it 'applies runtime overlays to each polling interval without restarting the actor' do
    delayed = Legion::Extensions::Tasker::Actor::FetchDelayedPush.allocate
    Legion::Settings.with_overlay(extensions: { tasker: { delayed_poll_interval_seconds: 7 } }) do
      expect(delayed.time).to eq(7)
    end
  end
end

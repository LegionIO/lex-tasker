# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_finder'
require 'legion/extensions/tasker/transport/messages/fetch_delayed'

module Legion
  module Extensions
    module Tasker
      module Runners
        module FetchDelayed
          extend self # -- Runner module methods need the included helpers.

          include Legion::Extensions::Tasker::Helpers::TaskFinder
          include Legion::Data::Helper

          def fetch(now: Time.now, **)
            counts = { success: true, dispatched: 0, cancelled: 0, expired: 0 }
            limit = settings.fetch(:delayed_batch_size)
            unroutable = nil
            tasker_find_delayed.each do |task|
              break if counts.values_at(:dispatched, :cancelled, :expired).sum >= limit

              blocked, payload = tasker_delayed_work(task: task, now: now)
              if blocked
                changed = Legion::Data::Model::Task.where(id: task[:id], status: task_status(name: :delayed)).update(status: blocked)
                counts[blocked == task_status(name: :cancelled) ? :cancelled : :expired] += changed
                next
              end
              next if task[:created] + tasker_stored_delay(task: task, payload: payload) > now

              dispatch = tasker_dispatch_from_task(task: task, payload: payload)
              counts[:dispatched] += 1 if tasker_deliver(task: task, dispatch: dispatch)
            rescue Legion::Transport::PublishRejected => e
              raise unless e.result[:status] == :unroutable

              # One missing binding must not prevent delivery to the other queues.
              handle_exception(e, level: :warn, handled: false, operation: :dispatch_delayed, task_id: task[:id])
              unroutable ||= e
            end
            raise unroutable if unroutable

            counts
          end

          def push(now: Time.now, **)
            return { success: false, requested: false, reason: :data_unavailable } unless data_connected?
            return { success: true, requested: false } unless tasker_poll_required?(now: now)

            Legion::Extensions::Tasker::Transport::Messages::FetchDelayed.new.publish!
            { success: true, requested: true }
          end

          private

          def tasker_delayed_work(task:, now:)
            parent = Legion::Data::Model::Task[task[:parent_id]] if task[:parent_id]
            blocked = tasker_blocked_status(task: task, now: now)
            blocked ||= tasker_blocked_status(task: parent.values, now: now) if parent
            return [blocked, nil] if blocked

            payload = tasker_stored_payload(task: task)
            if payload.is_a?(Hash)
              blocked = tasker_blocked_status(task: payload.fetch(:options, payload), now: now)
              blocked ||= tasker_blocked_status(task: payload[:payload], now: now) if payload[:payload].is_a?(Hash)
            end
            [blocked, payload]
          end

          def tasker_poll_required?(now:)
            pending = Legion::Data::Model::Task.where(status: task_status(name: :delayed))
            !pending.where(tasker_due(now: now)).empty?
          end

          # Test eligibility in the database. Only 0.3.x rows can lack task_delay and need the saved relationship delay.
          def tasker_due(now:)
            database = Legion::Data::Model::Task.db.database_type
            historical = case database
                         when :postgres
                           Sequel.cast(Sequel.function(:json_extract_path_text, Sequel.cast(:payload, :json), 'delay'), Float)
                         when :sqlite, :mysql
                           Sequel.function(:json_extract, :payload, '$.delay')
                         end
            delay = Sequel.function(:coalesce, :task_delay, historical, settings.fetch(:default_delay_seconds))
            case database
            when :sqlite
              Sequel.function(:julianday, :created, Sequel.join([delay, ' seconds'])) <= Sequel.function(:julianday, now)
            when :postgres
              Sequel.extract(:epoch, Sequel.cast(now, Time) - Sequel[:created]) >= delay
            when :mysql
              Sequel.function(:unix_timestamp, :created) + delay <= Sequel.function(:unix_timestamp, now)
            else
              Sequel[:created] <= now
            end
          end
        end
      end
    end
  end
end

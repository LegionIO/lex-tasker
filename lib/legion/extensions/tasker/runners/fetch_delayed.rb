# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_finder'
require 'legion/extensions/tasker/helpers/technical_recovery'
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
            handoff_error = nil
            pending = tasker_pending(now: now)
            pending.order(Sequel[:tasks][:created], Sequel[:tasks][:id]).each do |row|
              break if counts.values_at(:dispatched, :cancelled, :expired).sum >= limit

              task = row.values
              next if task[:status] == task_status(name: :dispatching) && !reserved_review?(task: task)

              blocked, payload = tasker_delayed_work(task: task, now: now)
              if blocked
                changed = Legion::Data::Model::Task.where(id: task[:id], status: task[:status]).update(status: blocked)
                counts[blocked == task_status(name: :cancelled) ? :cancelled : :expired] += changed
                next
              end
              next if task[:created] + tasker_stored_delay(task: task, payload: payload) > now

              dispatch = tasker_dispatch_from_task(task: task, payload: payload)
              counts[:dispatched] += 1 if tasker_deliver(task: task, dispatch: dispatch)
            rescue Legion::Transport::PublishRejected, Legion::Extensions::Tasker::Helpers::TaskFinder::SynapseUnavailable => e
              raise if e.is_a?(Legion::Transport::PublishRejected) && e.result[:status] != :unroutable

              # Let other queues progress before reporting a missing binding or plugin.
              handle_exception(e, level: :warn, handled: false, operation: :dispatch_delayed, task_id: task[:id])
              handoff_error ||= e
            end
            raise handoff_error if handoff_error

            counts
          end

          def push(now: Time.now, **opts)
            return { success: false, requested: false, reason: :data_unavailable } unless data_connected?

            requested = tasker_pending(now: now).any? { |row| row[:status] == task_status(name: :delayed) || reserved_review?(task: row.values) }
            Legion::Extensions::Tasker::Transport::Messages::FetchDelayed.new.publish! if requested
            recovery = opts[:technical_recovery]
            receipt = recovery.poll if recovery.is_a?(Legion::Extensions::Tasker::Helpers::TechnicalRecovery)
            return receipt.merge(requested: requested) if receipt

            { success: true, requested: requested }
          end

          private

          def tasker_delayed_work(task:, now:)
            parent = { status: task[:parent_status], cancelled_at: task[:parent_cancelled_at], deadline_at: task[:parent_deadline_at] }
            blocked = tasker_blocked_status(task: task, now: now)
            blocked ||= tasker_blocked_status(task: parent, now: now) if task[:parent_id]
            return [blocked, nil] if blocked

            payload = tasker_stored_payload(task: task)
            if payload.is_a?(Hash)
              blocked = tasker_blocked_status(task: payload.fetch(:options, payload), now: now)
              blocked ||= tasker_blocked_status(task: payload[:payload], now: now) if payload[:payload].is_a?(Hash)
            end
            [blocked, payload]
          end

          def tasker_pending(now:)
            model = Legion::Data::Model::Task
            task = Sequel[:tasks]
            parent = Sequel[:tasker_parent]
            review = Sequel[:tasker_review]
            reservation = Sequel.&({ task[:status] => task_status(name: :dispatching), task[:task_delay] => 0 },
                                   Sequel.~(task[:idempotency_key] => nil), Sequel.~(review[:id] => nil))
            pending = model.left_join(Sequel.as(:relationships, :tasker_review), id: task[:relationship_id], relationship_type: 'synapse_review')
                           .where(Sequel.|({ task[:status] => task_status(name: :delayed) }, reservation))
                           .where(Sequel.|({ review[:id] => nil }, { task[:tenant_id] => Legion::Settings.dig(:data, :tenant_id) }))
                           .left_join(Sequel.as(:tasks, :tasker_parent), id: task[:parent_id])
                           .select_all(:tasks)
                           .select_append(parent[:status].as(:parent_status), parent[:cancelled_at].as(:parent_cancelled_at))
            ready = Sequel.|(tasker_due(now: now), Sequel.~(task[:cancelled_at] => nil), Sequel.~(parent[:cancelled_at] => nil),
                             parent[:status] => tasker_cancelled_statuses + tasker_expired_statuses)
            if model.columns.include?(:deadline_at)
              pending = pending.select_append(parent[:deadline_at].as(:parent_deadline_at))
              ready = Sequel.|(ready, task[:deadline_at] <= now, parent[:deadline_at] <= now)
            end
            pending.where(ready)
          end

          # Test eligibility in the database. Only 0.3.x rows can lack task_delay and need the saved relationship delay.
          def tasker_due(now:)
            task = Sequel[:tasks]
            database = Legion::Data::Model::Task.db.database_type
            historical = case database
                         when :postgres
                           Sequel.cast(Sequel.function(:json_extract_path_text, Sequel.cast(task[:payload], :json), 'delay'), Float)
                         when :sqlite, :mysql
                           Sequel.function(:json_extract, task[:payload], '$.delay')
                         end
            delay = Sequel.function(:coalesce, task[:task_delay], historical, settings.fetch(:default_delay_seconds))
            case database
            when :sqlite
              Sequel.function(:julianday, task[:created], Sequel.join([delay, ' seconds'])) <= Sequel.function(:julianday, now)
            when :postgres
              Sequel.extract(:epoch, Sequel.cast(now, Time) - task[:created]) >= delay
            when :mysql
              Sequel.function(:unix_timestamp, task[:created]) + delay <= Sequel.function(:unix_timestamp, now)
            else
              task[:created] <= now
            end
          end
        end
      end
    end
  end
end

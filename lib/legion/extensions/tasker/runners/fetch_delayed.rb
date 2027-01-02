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
            handoff_error = nil
            unsupported = nil
            pending = Legion::Data::Model::Task.pending_delayed(now: now, limit: settings.fetch(:delayed_batch_size),
                                                                default_delay: settings.fetch(:default_delay_seconds),
                                                                stopped_parent_statuses: tasker_cancelled_statuses + tasker_expired_statuses)
            log.debug { "action=fetch_delayed selected=#{pending.length}" }
            pending.each do |task|
              payload = tasker_stored_payload(task: task)
              dispatch = tasker_dispatch_from_task(task: task, payload: payload)
              tasker_validate_dispatch!(task: task, dispatch: dispatch)
              blocked, payload = tasker_delayed_work(task: task, now: now, payload: payload)
              if blocked
                changed = Legion::Data::Model::Task.where(id: task[:id], status: task[:status]).update(status: blocked)
                counts[blocked == task_status(name: :cancelled) ? :cancelled : :expired] += changed
                next
              end
              next if task[:created] + tasker_stored_delay(task: task, payload: payload) > now

              counts[:dispatched] += 1 if tasker_deliver_saved(task: task, dispatch: dispatch)
            rescue Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch => e
              handle_exception(e, level: :warn, operation: :dispatch_delayed, task_id: task[:id])
              unsupported ||= e.result
            rescue Legion::Transport::PublishRejected => e
              raise if e.result[:status] != :unroutable

              # Let other queues progress before reporting a missing binding.
              handle_exception(e, level: :warn, handled: false, operation: :dispatch_delayed, task_id: task[:id])
              handoff_error ||= e
            end
            raise handoff_error if handoff_error

            if counts.values_at(:dispatched, :cancelled, :expired).sum.positive?
              log.info "action=fetch_delayed dispatched=#{counts[:dispatched]} cancelled=#{counts[:cancelled]} expired=#{counts[:expired]}"
            end
            unsupported ? counts.merge(unsupported) : counts
          end

          def push(now: Time.now, **)
            return { success: false, requested: false, reason: :data_unavailable } unless data_connected?

            requested = Legion::Data::Model::Task.pending_delayed(now: now, limit: 1, default_delay: settings.fetch(:default_delay_seconds),
                                                                  stopped_parent_statuses: tasker_cancelled_statuses + tasker_expired_statuses).any?
            Legion::Extensions::Tasker::Transport::Messages::FetchDelayed.new.publish! if requested
            log.debug { "action=delayed_wakeup requested=#{requested}" }
            { success: true, requested: requested }
          end
        end
      end
    end
  end
end

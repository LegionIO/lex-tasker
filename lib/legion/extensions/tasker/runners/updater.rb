# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_outcome'

module Legion
  module Extensions
    module Tasker
      module Runners
        module Updater
          extend self # -- Runner module methods need the included helpers.

          include Legion::Extensions::Tasker::Helpers::TaskOutcome

          def update_status(task_id:, status: nil, expected_status: nil, token: nil, **opts)
            log.debug { "action=update_task task_id=#{task_id} status_supplied=#{!status.nil?}" }
            task = Legion::Data::Model::Task[task_id]
            return { success: false, changed: false, task_id: task_id, reason: :missing, message: 'task nil' } unless task

            current = task[:status]
            if task_terminal_status?(status: current) || (expected_status && expected_status != current)
              return { success: true, changed: false, task_id: task_id, task: task.values }
            end

            running = status == task_status(name: :running)
            mismatch = tasker_update_mismatch(task: task, token: token, options: opts, running: running)
            if mismatch
              log.warn "action=update_task task_id=#{task_id} status=rejected reason=#{mismatch}"
              return { success: false, changed: false, task_id: task_id, reason: mismatch }
            end

            if tasker_receipt_required?(task: task, status: status, options: opts)
              event = tasker_verified_outcome(task: task, status: status, token: token, options: opts)
              unless event
                log.warn "action=update_task task_id=#{task_id} status=rejected reason=outcome_mismatch"
                return { success: false, changed: false, task_id: task_id, reason: :outcome_mismatch }
              end

            end
            values = tasker_update_values(task: task, status: status, options: opts)
            return { success: true, changed: false, task_id: task_id } if values.empty?

            selected = task.values.slice(:id, :status, :cancelled_at, :execution_token, :relationship_id)
            selected.merge!(task.values.slice(:function_id, :tenant_id, :attempt_id)) if event || running
            changed = Legion::Data::Model::Task.where(selected).update(values).positive?
            stored = task.refresh.values
            tasker_report_outcome(event: event, stored: stored, expected: selected.merge(values.slice(:status, :cancelled_at))) if changed && event
            log.debug { "action=update_task task_id=#{task_id} changed=#{changed}" }
            { success: true, changed: changed, task_id: task_id, updates: changed ? values : {}, task: stored }
          end
        end
      end
    end
  end
end

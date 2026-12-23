# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_finder'

module Legion
  module Extensions
    module Tasker
      module Runners
        module Updater
          extend self # -- Runner module methods need the included helpers.

          include Legion::Extensions::Tasker::Helpers::TaskFinder

          def update_status(task_id:, status: nil, expected_status: nil, token: nil, **opts)
            task = Legion::Data::Model::Task[task_id]
            return { success: false, changed: false, task_id: task_id, reason: :missing, message: 'task nil' } unless task

            current = task[:status]
            if task_terminal_status?(status: current) || (expected_status && expected_status != current)
              return { success: true, changed: false, task_id: task_id, task: task.values }
            end
            return { success: false, changed: false, task_id: task_id, reason: :token_mismatch } if task[:execution_token] && task[:execution_token] != token

            values = tasker_update_values(task: task, status: status, options: opts)
            return { success: true, changed: false, task_id: task_id } if values.empty?

            selected = task.values.slice(:id, :status, :cancelled_at, :execution_token)
            changed = Legion::Data::Model::Task.where(selected).update(values).positive?
            { success: true, changed: changed, task_id: task_id, updates: changed ? values : {}, task: task.refresh.values }
          end

          private

          def tasker_update_values(task:, status:, options:)
            return { status: task_status(name: :cancelled) } if task[:cancelled_at]

            values = options.slice(:function_args, :payload, :results, :cancelled_at)
            if values[:cancelled_at]
              values = values.slice(:cancelled_at) if status && !tasker_cancelled_statuses.include?(status)
              status = task_status(name: :cancelled)
            end
            values[:status] = status if status
            %i[function_args payload results].each do |column|
              values[column] = json_dump(values[column]) if values.key?(column) && !values[column].is_a?(String)
            end
            values
          end
        end
      end
    end
  end
end

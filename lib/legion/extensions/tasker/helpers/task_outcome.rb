# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_finder'

module Legion
  module Extensions
    module Tasker
      module Helpers
        module TaskOutcome
          include Legion::Extensions::Tasker::Helpers::TaskFinder

          def tasker_update_mismatch(task:, token:, options:, running:, **)
            return :token_mismatch if task[:execution_token] && task[:execution_token] != token
            return unless running

            # Older senders can omit scope on an unclaimed task. A worker
            # marking a task running must match every field it does supply.
            return :token_mismatch if token != task[:execution_token]
            return :tenant_mismatch if options.key?(:tenant_id) && options[:tenant_id] != task[:tenant_id]
            return :attempt_mismatch if options.key?(:attempt_id) && options[:attempt_id].to_s != task[:attempt_id].to_s

            nil
          end

          def tasker_receipt_required?(options:, **)
            options.key?(:runner_outcome)
          end

          def tasker_verified_outcome(task:, status:, token:, options:, **)
            receipt = options[:runner_outcome]
            return unless receipt.is_a?(Hash)
            return unless Legion::Transport::Task::Protocol::TERMINAL_STATUSES.include?(status)
            return unless %i[runner_class function].all? { |key| receipt[key].is_a?(String) && !receipt[key].empty? }
            return unless task[:tenant_id].nil? || task[:tenant_id] == options[:tenant_id]
            return unless tasker_execution_matches?(task: task.values, token: token, attempt_id: receipt[:attempt_id], tenant_id: options[:tenant_id])

            function = task.function
            runner = function&.runner
            return unless runner && function[:name] == receipt[:function] && runner[:namespace] == receipt[:runner_class]

            { task_id: task.id, runner_class: runner[:namespace], function: function[:name], tenant_id: task[:tenant_id] || options[:tenant_id],
              attempt_id: receipt[:attempt_id], outcome_code: tasker_outcome_code(receipt: receipt) }.compact
          end

          def tasker_outcome_code(receipt:, **)
            code = receipt[:outcome_code]
            return unless code.is_a?(String) && code.ascii_only? && code.match?(/\A[a-z][a-z0-9_]{0,63}\z/)

            code.dup.freeze
          end

          def tasker_report_outcome(event:, stored:, expected:, **)
            # Only the LegionIO host supplies the process event bus. Standalone
            # Tasker callers have no consumers and need no host dependency.
            return unless defined?(Legion::Events)
            return unless stored.slice(*expected.keys) == expected

            status = stored.fetch(:status).dup
            name = %w[task.completed task.skipped task.cancelled].include?(status) ? status : task_status(name: :failed)
            Legion::Events.emit(name, **event.transform_values(&:dup), status: status)
            log.info "action=task_outcome task_id=#{event[:task_id]} status=#{status}"
          end

          def tasker_update_values(task:, status:, options:, **)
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

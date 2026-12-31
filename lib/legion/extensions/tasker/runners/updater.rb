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

            running = status == task_status(name: :running)
            mismatch = tasker_update_mismatch(task: task, token: token, options: opts, running: running)
            return { success: false, changed: false, task_id: task_id, reason: mismatch } if mismatch

            if tasker_receipt_required?(task: task, status: status, options: opts)
              event = tasker_verified_outcome(task: task, status: status, token: token, options: opts)
              return { success: false, changed: false, task_id: task_id, reason: :outcome_mismatch } unless event

              opts = opts.except(:results) if event[:gaia_private]
            end
            values = tasker_update_values(task: task, status: status, options: opts)
            return { success: true, changed: false, task_id: task_id } if values.empty?

            selected = task.values.slice(:id, :status, :cancelled_at, :execution_token, :relationship_id)
            selected.merge!(task.values.slice(:function_id, :tenant_id, :attempt_id)) if event || running
            changed = Legion::Data::Model::Task.where(selected).update(values).positive?
            stored = task.refresh.values
            tasker_report_outcome(event: event, stored: stored, expected: selected.merge(values.slice(:status, :cancelled_at))) if changed && event
            { success: true, changed: changed, task_id: task_id, updates: changed ? values : {}, task: stored }
          end

          private

          def tasker_update_mismatch(task:, token:, options:, running:)
            return :token_mismatch if task[:execution_token] && task[:execution_token] != token
            return unless running

            # Older senders can omit scope on an unclaimed task. A worker
            # marking a task running must match every field it does supply.
            return :token_mismatch if token != task[:execution_token]
            return :tenant_mismatch if options.key?(:tenant_id) && options[:tenant_id] != task[:tenant_id]
            return :attempt_mismatch if options.key?(:attempt_id) && options[:attempt_id].to_s != task[:attempt_id].to_s

            nil
          end

          def tasker_receipt_required?(task:, status:, options:)
            return true if options.key?(:runner_outcome)
            return false unless status == task_status(name: :completed) && task[:relationship_id]
            return false if task[:cancelled_at] || options[:cancelled_at]

            # Older hosts can report a skipped review as a bare completion.
            task.relationship&.[](:relationship_type) == 'synapse_review'
          end

          def tasker_verified_outcome(task:, status:, token:, options:)
            receipt = options[:runner_outcome]
            return unless receipt.is_a?(Hash)
            return unless [true, false].include?(receipt.fetch(:gaia_private, false))
            return unless Legion::Transport::Task::Protocol::TERMINAL_STATUSES.include?(status)
            return unless %i[runner_class function].all? { |key| receipt[key].is_a?(String) && !receipt[key].empty? }
            return unless task[:tenant_id].nil? || task[:tenant_id] == options[:tenant_id]
            return unless tasker_execution_matches?(task: task.values, token: token, attempt_id: receipt[:attempt_id], tenant_id: options[:tenant_id])

            function = task.function
            runner = function&.runner
            return unless runner && function[:name] == receipt[:function] && runner[:namespace] == receipt[:runner_class]

            { task_id: task.id, runner_class: runner[:namespace], function: function[:name], tenant_id: task[:tenant_id] || options[:tenant_id],
              attempt_id: receipt[:attempt_id], gaia_private: receipt[:gaia_private], outcome_code: tasker_outcome_code(receipt: receipt) }.compact
          end

          def tasker_outcome_code(receipt:)
            return if receipt[:gaia_private]

            code = receipt[:outcome_code]
            return unless code.is_a?(String) && code.ascii_only? && code.match?(/\A[a-z][a-z0-9_]{0,63}\z/)

            code.dup.freeze
          end

          def tasker_report_outcome(event:, stored:, expected:)
            # Only the LegionIO host supplies the process event bus. Standalone
            # Tasker callers have no consumers and need no host dependency.
            return unless defined?(Legion::Events)
            return unless stored.slice(*expected.keys) == expected

            status = stored.fetch(:status).dup
            name = %w[task.completed task.skipped task.cancelled].include?(status) ? status : task_status(name: :failed)
            model = Legion::Data::Model::Task
            return Legion::Events.emit(name, **event, status: status) unless model.db.in_transaction?

            # The caller can reuse the delivery and the returned fields before commit.
            event = event.transform_values(&:dup)
            expected = expected.transform_values(&:dup)
            model.db.after_commit(savepoint: true) do
              Legion::Events.emit(name, **event, status: status) if model.where(expected).any?
            end
          end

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

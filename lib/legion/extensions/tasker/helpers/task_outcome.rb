# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_finder'
require 'securerandom'

module Legion
  module Extensions
    module Tasker
      module Helpers
        module TaskOutcome
          include Legion::Extensions::Tasker::Helpers::TaskFinder

          def tasker_update_mismatch(task:, token:, options:, running:, status: nil, **)
            mismatch = tasker_update_identity_mismatch(task: task.values, options: options, status: status) ||
                       tasker_payload_mismatch(task: task.values, options: options) ||
                       tasker_claim_update_mismatch(task: task, token: token, options: options)
            return mismatch if mismatch
            return if tasker_saved_claim(task: task.values)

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

            if tasker_saved_claim(task: task.values)
              destination = tasker_stored_payload(task: task.values).fetch(:options)
              function_name = destination[:function]
              runner_class = destination[:runner_class]
            else
              function = task.function
              runner = function&.runner
              return unless runner

              function_name = function[:name]
              runner_class = runner[:namespace]
            end
            return unless function_name == receipt[:function] && runner_class == receipt[:runner_class]

            { task_id: task.id, runner_class: runner_class, function: function_name, tenant_id: task[:tenant_id] || options[:tenant_id],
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
          rescue RuntimeError, IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :report_task_outcome, task_id: event[:task_id])
          end

          def tasker_update_values(task:, status:, options:, **)
            return { status: task_status(name: :cancelled) } if task[:cancelled_at]

            values = options.slice(:function_args, :payload, :results, :cancelled_at)
            if values[:cancelled_at]
              values = values.slice(:cancelled_at) if status && !tasker_cancelled_statuses.include?(status)
              status = task_status(name: :cancelled)
            end
            values[:status] = status if status
            values = values.slice(:status, :cancelled_at) if options[:cancelled_at] && tasker_saved_claim(task: task.values)
            values = tasker_preserve_payload(task: task, values: values)
            %i[function_args payload results].each do |column|
              values[column] = json_dump(values[column]) if values.key?(column) && !values[column].is_a?(String)
            end
            values
          end

          private

          def tasker_update_identity_mismatch(task:, options:, status:, **)
            return :target_mismatch if options.key?(:function_id) && options[:function_id] != task[:function_id]

            receipt = options[:runner_outcome]
            return :outcome_mismatch if receipt.is_a?(Hash) && options.key?(:attempt_id) && options[:attempt_id] != receipt[:attempt_id]
            return unless status == task_status(name: :completed) && !task[:cancelled_at] && !options[:cancelled_at]

            payload = tasker_stored_payload(task: task)
            return unless tasker_canonical_payload?(payload: payload) && payload.key?(:entry_binding)

            :execution_claim_unavailable unless payload[:execution]
          end

          def tasker_update_selection(task:, verify_identity:, **)
            selected = task.slice(:id, :status, :cancelled_at, :execution_token, :relationship_id)
            selected.merge!(task.slice(:payload, :function_args, :function_id, :tenant_id, :parent_id, :master_id)) if tasker_managed_payload?(task: task)
            selected.merge!(task.slice(:function_id, :tenant_id, :attempt_id)) if verify_identity
            selected
          end

          def tasker_apply_update(task:, selected:, values:, **)
            return { success: true, changed: tasker_models::Task.where(selected).update(values).positive? } unless tasker_managed_payload?(task: task)

            result = tasker_compare_task(task: task, values: values)
            return { success: false, changed: false } if result[:reason] == :unavailable

            { success: true, changed: result[:success] && result[:changed] }
          end

          def tasker_claim_execution(task_id:, function_id:, args:, context:, **)
            refusal = { success: false, claimed: false, may_execute: false, task_id: task_id }
            return refusal.merge(reason: :data_unavailable) unless data_connected?

            task = tasker_models::Task[task_id]&.values
            return refusal.merge(reason: :missing) unless task

            mismatch = tasker_claim_input_mismatch(task: task, function_id: function_id, args: args, context: context)
            return refusal.merge(status: task[:status], reason: mismatch) if mismatch

            payload = tasker_stored_payload(task: task)
            return tasker_claim_replay(task: task, execution: payload[:execution]) if payload.key?(:execution)

            tasker_claim_new(task: task, payload: payload, function_id: function_id, args: args, context: context, refusal: refusal)
          rescue Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :claim_execution, task_id: task_id)
            reason = e.is_a?(Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch) ? e.reason : :execution_claim_unavailable
            { success: false, claimed: false, may_execute: false, task_id: task_id, status: task && task[:status], reason: reason }
          end

          def tasker_claim_new(task:, payload:, function_id:, args:, context:, refusal:, **)
            return refusal.merge(status: task[:status], reason: :execution_claim_unavailable) unless task[:status] == task_status(name: :queued)
            return refusal.merge(status: task[:status], reason: :execution_claim_unavailable) if task[:execution_token] || task[:attempt_id]

            binding = tasker_bound_binding(task: task, context: context)
            tasker_check_graph!(task: task, binding: binding) if binding
            mismatch = tasker_claim_destination_mismatch(task: task, payload: payload)
            return refusal.merge(status: task[:status], reason: mismatch) if mismatch

            execution = { attempt_id: SecureRandom.uuid, execution_token: SecureRandom.hex(32) }
            matched = tasker_compare_task(task: task, values: { status:  task_status(name: :running),
                                                                payload: json_dump(payload.merge(execution: execution)) })
            if matched[:success] && matched[:changed]
              return { success: true, claimed: true, may_execute: true, task_id: task[:id],
                       status: task_status(name: :running), **execution }
            end
            tasker_claim_after_write(task: task, payload: payload, function_id: function_id, args: args, context: context, refusal: refusal)
          end

          def tasker_claim_after_write(task:, payload:, function_id:, args:, context:, refusal:, **)
            current = tasker_models::Task[task[:id]]&.values
            return refusal.merge(reason: :missing) unless current

            saved = tasker_stored_payload(task: current)
            if tasker_canonical_payload?(payload: saved) && saved[:entry_binding] == payload[:entry_binding] &&
               saved[:options] == payload[:options] &&
               tasker_claim_input_mismatch(task: current, function_id: function_id, args: args, context: context).nil?
              return tasker_claim_replay(task: current, execution: saved[:execution])
            end

            refusal.merge(status: current[:status], reason: :execution_claim_unavailable)
          end

          def tasker_claim_input_mismatch(task:, function_id:, args:, context:, **)
            return :target_mismatch unless task[:function_id] == function_id
            return :tenant_mismatch unless context[:tenant_id] == task[:tenant_id]
            return :execution_claim_mismatch if context[:execution_token] || context[:attempt_id]

            payload = tasker_stored_payload(task: task)
            return :execution_claim_unavailable unless tasker_canonical_payload?(payload: payload)

            options = payload[:options]
            return :target_mismatch unless options[:function_id] == task[:function_id]
            return :target_mismatch unless options[:task_id].nil? || options[:task_id] == task[:id]
            return :tenant_mismatch unless options[:tenant_id] == task[:tenant_id]
            return :input_mismatch unless options[:args] == json_load(json_dump(args)) && json_load(task[:function_args]) == options[:args]
            return :lineage_mismatch unless tasker_claim_lineage_matches?(task: task, options: options, context: context)

            binding = tasker_bound_binding(task: task, context: context)
            return :chain_binding_mismatch if binding && options[:chain_id] != binding[:chain_id]

            nil
          end

          def tasker_claim_destination_mismatch(task:, payload:, **)
            mismatch = tasker_claim_state_mismatch(task: task, payload: payload)
            return mismatch if mismatch

            options = payload[:options]

            function = tasker_models::Function.where(id: task[:function_id], active: true, remote_invocable: true).first
            runner = function&.runner
            extension = runner&.extension
            return :target_unavailable unless tasker_target_eligible?(function: function, runner: runner, extension: extension, tenant_id: task[:tenant_id])

            registration = { function: function, runner: runner, extension: extension }
            return :target_mismatch if payload[:target_revision] && payload[:target_revision] != tasker_target_revision(registration: registration)

            return :target_mismatch unless tasker_target_matches?(options: options, registration: registration)
            return :target_mismatch unless options[:runner_routing_key] == options[:routing_key]
            return :input_unavailable unless payload[:message_type] == Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic)

            nil
          end

          def tasker_claim_state_mismatch(task:, payload:, **)
            tasker_validate_dispatch!(task: task, dispatch: payload)
            blocked = tasker_blocked_status(task: task) || tasker_blocked_status(task: payload[:options])
            return :cancelled if blocked == task_status(name: :cancelled)
            return :expired if blocked

            nil
          end

          def tasker_claim_lineage_matches?(task:, options:, context:, **)
            %i[parent_id master_id relationship_id].all? do |field|
              options[field] == task[field] && (!context.key?(field) || context[field] == task[field])
            end
          end

          def tasker_claim_replay(task:, execution:, **)
            result = { success: false, claimed: false, may_execute: false, task_id: task[:id], status: task[:status],
                       reason: :execution_claim_unavailable }
            return result unless tasker_claim_record_valid?(execution: execution)

            result.except(:reason).merge(success: true, **execution.slice(:attempt_id, :execution_token))
          end

          def tasker_saved_claim(task:, **)
            payload = tasker_stored_payload(task: task)
            return unless tasker_canonical_payload?(payload: payload)

            payload[:execution]
          end

          def tasker_managed_payload?(task:, **)
            payload = tasker_stored_payload(task: task)
            tasker_canonical_payload?(payload: payload) && Legion::Extensions::Tasker::PAYLOAD_METADATA.any? { |key| payload.key?(key) }
          end

          def tasker_payload_mismatch(task:, options:, **)
            payload = tasker_stored_payload(task: task)
            if options.key?(:payload)
              incoming = options[:payload].is_a?(String) ? json_load(options[:payload]) : options[:payload]
              mismatch = tasker_payload_replacement_mismatch(payload: payload, incoming: incoming, managed: tasker_managed_payload?(task: task))
              return mismatch if mismatch
            end
            return unless tasker_managed_payload?(task: task) && payload.key?(:execution) && options.key?(:function_args)

            supplied = options[:function_args].is_a?(String) ? json_load(options[:function_args]) : options[:function_args]
            saved = task[:function_args].is_a?(String) ? json_load(task[:function_args]) : task[:function_args]
            :input_mismatch unless supplied == saved
          end

          def tasker_payload_replacement_mismatch(payload:, incoming:, managed:, **)
            return :payload_mismatch if managed && !incoming.is_a?(Hash)
            return unless incoming.is_a?(Hash)

            if tasker_canonical_payload?(payload: incoming) || managed
              altered = Legion::Extensions::Tasker::PAYLOAD_METADATA.any? do |key|
                incoming.key?(key) && (!tasker_canonical_payload?(payload: payload) || !payload.key?(key) || incoming[key] != payload[key])
              end
              return :payload_mismatch if altered
            end
            return unless managed && payload.key?(:execution) && incoming.key?(:options)

            :payload_mismatch unless incoming[:options] == payload[:options]
          end

          def tasker_claim_update_mismatch(task:, token:, options:, **)
            execution = tasker_saved_claim(task: task.values)
            return unless execution
            return :execution_claim_unavailable unless tasker_claim_record_valid?(execution: execution)
            return if options[:cancelled_at]

            payload = tasker_stored_payload(task: task.values)
            mismatch = tasker_claim_input_mismatch(task: task.values, function_id: task[:function_id], args: payload[:options][:args],
                                                   context: { tenant_id: task[:tenant_id] })
            return mismatch if mismatch

            return :token_mismatch unless execution[:execution_token] == token
            return :attempt_mismatch unless execution[:attempt_id] == options[:attempt_id]
            return :tenant_mismatch unless task[:tenant_id] == options[:tenant_id]
            return :target_mismatch if options.key?(:function_id) && options[:function_id] != task[:function_id]
            return :target_mismatch unless options.key?(:function_id) || options.key?(:runner_outcome)

            nil
          end

          def tasker_preserve_payload(task:, values:, **)
            return values unless values.key?(:payload) && tasker_managed_payload?(task: task.values)

            existing = tasker_stored_payload(task: task.values)
            incoming = values[:payload].is_a?(String) ? json_load(values[:payload]) : values[:payload]
            values.merge(payload: existing.merge(incoming))
          end
        end
      end
    end
  end
end

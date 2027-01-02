# frozen_string_literal: true

module Legion
  module Extensions
    module Tasker
      module Helpers
        module BoundDispatch
          private

          def tasker_send_bound(task_id:, message:, dispatch:, pending:, queued:, **)
            tasker_bound_refusal!(task: { id: task_id }, reason: :submission_unavailable) unless tasker_models::Task[task_id]
            type = Legion::Transport::Task::Protocol::MESSAGE_TYPES.key(dispatch[:message_type])
            result = tasker_publish(type: type, options: dispatch.fetch(:options), message: message,
                                    publication: { publisher_confirm: true, mandatory: true, return_result: true, spool: false })
            task = tasker_models::Task[task_id]&.values
            tasker_store_bound_result(task: task, result: result) if task && task[:parent_id].nil? && !transport_lite_mode?
            { success: true, sent: true }
          rescue Legion::Transport::PublishRejected => e
            task = tasker_models::Task[task_id]&.values
            definite = e.result[:accepted] == false && %i[unroutable nacked].include?(e.result[:status])
            tasker_store_bound_result(task: task, result: e.result) if task && task[:parent_id].nil? && definite
            tasker_restore_bound_pending(task_id: task_id, pending: pending, queued: queued) if definite
            handle_exception(e, level: :warn, handled: false, operation: :publish_bound_task, task_id: task_id)
            raise
          rescue Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge, Legion::Transport::TenantQuota::QuotaExceededError => e
            tasker_store_preparation_refusal(task_id: task_id, error: e)
            tasker_restore_bound_pending(task_id: task_id, pending: pending, queued: queued)
            handle_exception(e, level: :warn, handled: false, operation: :prepare_bound_publication, task_id: task_id)
            raise
          end

          def tasker_store_bound_result(task:, result:, **)
            return false unless result.is_a?(Hash)

            accepted = result[:accepted] == true && result[:status] == :accepted
            refused = result[:accepted] == false && %i[unroutable nacked encryption_not_ready payload_too_large tenant_quota_exceeded].include?(result[:status])
            return false unless accepted || refused

            payload = tasker_stored_payload(task: task)
            evidence = result.slice(:accepted, :status, :message_id, :correlation_id, :exchange, :routing_key)
            return false unless tasker_publication_identity_matches?(evidence: evidence, options: payload.fetch(:options))

            updated = json_dump(payload.merge(publication: evidence))
            matched = tasker_compare_task(task: task, values: { payload: updated })
            matched[:success] && matched[:changed]
          end

          def tasker_store_preparation_refusal(task_id:, error:, **)
            task = tasker_models::Task[task_id]&.values
            return unless task && task[:parent_id].nil?

            status = case error
                     when Legion::Transport::EncryptionNotReady then :encryption_not_ready
                     when Legion::Transport::PayloadTooLarge then :payload_too_large
                     when Legion::Transport::TenantQuota::QuotaExceededError then :tenant_quota_exceeded
                     end
            options = tasker_stored_payload(task: task).fetch(:options)
            result = options.slice(:message_id, :correlation_id, :exchange, :routing_key).merge(accepted: false, status: status)
            tasker_store_bound_result(task: task, result: result)
          end

          def tasker_restore_bound_pending(task_id:, pending:, queued:, **)
            task = tasker_models::Task[task_id]&.values
            return false unless task && task[:status] == queued && task[:cancelled_at].nil?

            matched = tasker_compare_task(task: task, values: { status: pending })
            matched[:success] && matched[:changed]
          end

          def tasker_capture_dispatch_exchange(dispatch:, **)
            options = dispatch.fetch(:options)
            message = tasker_native_message(dispatch: dispatch, options: options)
            identity = tasker_message_identity(message: message, options: options)
            dispatch.merge(options: options.merge(exchange: identity[:exchange]))
          end

          def tasker_publish_bound(task:, dispatch:, pending:, queued:, expected_revision: nil, **)
            prepared = tasker_prepare_bound(task: task, dispatch: dispatch, expected_revision: expected_revision)
            return prepared unless prepared[:success]

            graph = prepared[:graph]
            parent = prepared[:parent]
            payload = prepared[:payload]
            claim = tasker_models::Task.update_bound(expected_task: tasker_guard_task(task: task),
                                                     values: { status: task_status(name: :dispatching), payload: json_dump(payload) },
                                                     expected_graph: graph, expected_parent: parent && tasker_guard_task(task: parent))
            return { success: false, sent: false, reason: :admission_precondition_failed } unless claim[:success]

            claimed = task.merge(status: task_status(name: :dispatching), payload: json_dump(payload))

            ready = tasker_models::Task.update_bound(expected_task: tasker_guard_task(task: claimed),
                                                     values: { status: queued, payload: claimed[:payload] }, expected_graph: graph,
                                                     expected_parent: parent && tasker_guard_task(task: parent))
            return { success: false, sent: false, reason: :admission_precondition_failed } unless ready[:success]

            return tasker_submit_local(task: claimed.merge(status: queued)) if payload[:message_type] == 'local'

            tasker_send_bound(task_id: task[:id], message: prepared[:message], dispatch: payload, pending: pending, queued: queued)
          end

          def tasker_prepare_bound(task:, dispatch:, expected_revision: nil, **)
            return { success: false, sent: false, reason: :chain_admission_unavailable } unless tasker_bound_writes_available?

            binding = tasker_bound_binding(task: task)
            tasker_bound_refusal!(task: task, reason: :chain_binding_mismatch) unless binding
            tasker_validate_dispatch!(task: task, dispatch: dispatch)
            blocked = tasker_blocked_status(task: task) || tasker_blocked_status(task: dispatch.fetch(:options))
            tasker_bound_refusal!(task: task, reason: blocked.to_sym) if blocked

            snapshot = tasker_check_graph!(task: task, binding: binding)
            tasker_bound_refusal!(task: task, reason: :graph_revision_mismatch) if expected_revision && expected_revision != binding[:graph_revision]
            parent = tasker_bound_delivery_parent(task: task, dispatch: dispatch, binding: binding, snapshot: snapshot)
            graph = tasker_guard_graph(snapshot: snapshot, root_function_id: binding[:root_function_id], tenant_id: binding[:tenant_id],
                                       parent: parent, local_root: parent.nil? && dispatch[:message_type] == 'local')
            tasker_bound_refusal!(task: task, reason: :graph_revision_unavailable) unless graph
            if dispatch[:message_type] == 'local'
              tasker_validate_local!(task: task, dispatch: dispatch, graph: graph, parent: parent)
              return { success: true, payload: dispatch, graph: graph, parent: parent }
            end

            registration = tasker_registration(function_id: task[:function_id], tenant_id: task[:tenant_id])
            unless registration && dispatch[:target_revision] == tasker_target_revision(registration: registration) &&
                   tasker_target_matches?(options: dispatch[:options], registration: registration)
              tasker_bound_refusal!(task: task, reason: :target_mismatch)
            end
            payload, message = tasker_bound_message(task: task, dispatch: dispatch)
            { success: true, payload: payload, message: message, graph: graph, parent: parent }
          end

          def tasker_bound_delivery_parent(task:, dispatch:, binding:, snapshot:, **)
            return unless task[:parent_id]

            parent = tasker_models::Task[task[:parent_id]]&.values
            edge = snapshot[:graph][:relationships].find { |row| row[:id] == task[:relationship_id] }
            unless parent && edge && edge[:active] && edge == dispatch[:relationship_snapshot] &&
                   edge[:action_id] == task[:function_id] && edge[:trigger_id] == parent[:function_id]
              tasker_bound_refusal!(task: task, reason: :chain_binding_mismatch)
            end
            unless parent[:status] == task_status(name: :completed) && tasker_bound_binding(task: parent) == binding &&
                   parent[:tenant_id] == task[:tenant_id] && tasker_bound_parent_result?(parent: parent, dispatch: dispatch)
              tasker_bound_refusal!(task: task, reason: :parent_mismatch)
            end
            tasker_verify_child_rules!(task: task, edge: edge, parent: parent, options: dispatch[:options])
            tasker_bound_refusal!(task: task, reason: :parent_mismatch) if tasker_blocked_status(task: parent)
            parent
          end

          def tasker_verify_child_rules!(task:, edge:, parent:, options:, **)
            rules = tasker_rule_options(edge: edge, parent: parent)
            unless options.values_at(:conditions, :transformation, :engine) == edge.values_at(:conditions, :transformation, :engine) &&
                   options.slice(:schema, :engine_options) == rules && task[:task_delay] == tasker_delay_seconds(delay: edge[:delay]).ceil
              tasker_bound_refusal!(task: task, reason: :chain_binding_mismatch)
            end
          end

          def tasker_bound_parent_result?(parent:, dispatch:, **)
            return false if parent[:results].nil?

            index = dispatch[:child_index]
            return false unless index.is_a?(Integer) && index >= 0

            results = parent[:results].is_a?(String) ? json_load(parent[:results]) : parent[:results]
            return false if results.is_a?(Array) ? index >= results.length : !index.zero?

            original = results.is_a?(Array) ? results[index] : results
            original == json_load(json_dump(dispatch[:options][:results]))
          end

          def tasker_bound_message(task:, dispatch:, **)
            options = dispatch.fetch(:options).merge(task_id: task[:id])
            options[:message_id] ||= task[:id]
            options[:correlation_id] ||= options[:parent_id] || task[:id]
            options[:type] = dispatch[:message_type] unless dispatch[:message_type] == Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic)
            message = tasker_native_message(dispatch: dispatch, options: options)
            expected = tasker_message_identity(message: message, options: options)
            unless options[:exchange] == expected[:exchange] && options[:routing_key] == expected[:routing_key]
              tasker_bound_refusal!(task: task, reason: :target_mismatch)
            end
            [dispatch.merge(options: options), message]
          end

          def tasker_native_message(dispatch:, options:, **)
            unless %w[dynamic subtask transform].include?(dispatch[:message_type])
              tasker_bound_refusal!(task: { id: options[:task_id] }, reason: :unsupported_dispatch)
            end
            dynamic = dispatch[:message_type] == Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic)
            type = Legion::Transport::Task::Protocol::MESSAGE_TYPES.key(dispatch[:message_type])
            message = tasker_message(type: type, options: dynamic ? options : options.except(:exchange))
            if dynamic
              function = message.function
              registration = { function: function, runner: function.runner, extension: function.runner.extension }
              unless tasker_target_revision(registration: registration) == dispatch[:target_revision]
                tasker_bound_refusal!(task: { id: options[:task_id] }, reason: :target_mismatch)
              end
            end
            message
          end

          def tasker_message_identity(message:, options:, **)
            destination = message.exchange
            tenant = Legion::Transport::TenantTopology.resolve_tenant_id(tenant_id: options[:tenant_id])
            exchange = if destination.is_a?(Class)
                         destination.declaration(name: message.publish_exchange_name, tenant_id: tenant)[:name]
                       else
                         destination.name
                       end
            { message_id: message.message_id, correlation_id: message.correlation_id, exchange: exchange, routing_key: message.routing_key }
          end

          def tasker_bound_refusal!(task:, reason:, **)
            raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: task, reason: reason)
          end
        end
      end
    end
  end
end

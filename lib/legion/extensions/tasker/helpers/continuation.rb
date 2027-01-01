# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_finder'

module Legion
  module Extensions
    module Tasker
      module Helpers
        module Continuation
          include Legion::Extensions::Tasker::Helpers::TaskFinder

          def tasker_children_result(children:, **)
            { success: true, subtasks: children.length, created: children.count { |child| child[:created] },
              task_ids: children.map { |child| child[:task][:id] } }
          end

          def tasker_parent(task_id:, **)
            return { depth: 0 } if task_id.nil?

            parent = Legion::Data::Model::Task[task_id]
            raise ArgumentError, 'subtask parent does not exist' unless parent

            parent.values
          end

          def tasker_parent_stop(task:, **)
            blocked = tasker_blocked_status(task: task)
            return blocked if blocked

            status = task[:status]
            return unless task_terminal_status?(status: status)
            return if [task_status(name: :completed), 'complete', 'completed'].include?(status)

            status
          end

          def tasker_parent_ready?(parent:, trigger_id:, context:, **)
            return true unless context.key?(:required_parent_status)
            return false unless context[:required_parent_status] == task_status(name: :completed)
            return false unless parent[:id] && parent[:function_id] == trigger_id
            return false unless tasker_execution_matches?(task: parent, token: context[:execution_token], attempt_id: context[:attempt_id],
                                                          tenant_id: context[:tenant_id])

            raise "Task #{parent[:id]} is awaiting completion" unless task_terminal_status?(status: parent[:status])

            parent[:status] == context[:required_parent_status] && tasker_result_matches?(parent: parent, context: context)
          end

          def tasker_result_matches?(parent:, context:, **)
            return true unless parent[:results] && (parent[:relationship_id] || tasker_bound_binding(task: parent))

            result = context.fetch(:result) { context[:results] }
            json_load(parent[:results]) == json_load(json_dump(result))
          end

          def tasker_child_depth(parent:, context:, count:, **)
            policy = settings.fetch(:execution)
            depth = [Integer(parent[:depth]), Integer(context.fetch(:depth, parent[:depth]))].max + 1
            raise ArgumentError, 'task chain depth exceeds configured maximum' if depth > policy.fetch(:max_depth)
            raise ArgumentError, 'task fanout exceeds configured maximum' if count > policy.fetch(:max_fanout)

            depth
          end

          def tasker_relationships(trigger:, context:, parent: nil, **)
            binding = tasker_bound_binding(task: parent, context: context) if parent
            if binding
              tasker_check_graph!(task: parent, binding: binding)
              relationships = find_subtasks(trigger_id: trigger[:function_id], chain_id: binding[:chain_id])
              return [] if relationships.empty?

              # Current Data has no same-statement graph/creation guard. The
              # completed parent stays intact until that real owner can admit a child.
              raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: parent, reason: :graph_revision_unavailable)
            end
            find_subtasks(trigger_id: trigger[:function_id]).select do |relationship|
              relationship[:allow_new_chains] || (relationship[:chain_id] && relationship[:chain_id] == context[:chain_id])
            end
          end

          def tasker_create_child(relationship:, parent:, trigger:, result:, index:, depth:, context:, **)
            key = "task:#{parent[:id]}:relationship:#{relationship[:relationship_id]}:child:#{index}" if parent[:id]
            existing = tasker_existing_child(key: key) if key
            return tasker_deliver_child(task: existing, created: false) if existing

            delay = tasker_delay_seconds(delay: relationship[:delay])
            envelope = tasker_child_envelope(relationship: relationship, parent: parent, trigger: trigger, result: result, depth: depth, context: context)
            stage = tasker_stage(envelope: envelope)
            dispatch = { relationship_type: relationship[:relationship_type], child_index: index, message_type: stage[:message_type],
                         options: envelope.merge(routing_key: stage[:routing_key]) }
            values = {
              relationship_id: relationship[:relationship_id], function_id: relationship[:function_id],
              parent_id: parent[:id], master_id: envelope[:master_id], depth: depth,
              status: task_status(name: :delayed), task_delay: delay.ceil,
              payload: json_dump(dispatch), function_args: json_dump(envelope[:args])
            }
            values[:tenant_id] = envelope[:tenant_id] if envelope.key?(:tenant_id)
            child = tasker_store_child(key: key, values: values, envelope: envelope, context: context)
            tasker_deliver_child(**child) if child
          end

          def tasker_child_envelope(relationship:, parent:, trigger:, result:, depth:, context:, **)
            metadata = context.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS).except(:task_id, :message_id, :execution_token, :attempt_id)
            envelope = metadata.merge(relationship.slice(:relationship_id, :chain_id, :function_id, :function, :runner_class, :runner_id,
                                                         :runner_routing_key, :debug, :conditions, :transformation, :engine, :schema, :engine_options).compact)
            original = context[:original_args]
            envelope.merge!(function_args: original, args: result.is_a?(Hash) ? result : context.fetch(:args, original), results: result,
                            parent_id: parent[:id], master_id: parent[:master_id] || parent[:id] || context[:master_id], depth: depth,
                            trigger_runner_id: trigger[:runner_id], trigger_function_id: trigger[:function_id])
            deadlines = [parent[:deadline_at], context[:deadline_at]].compact.map { |value| value.is_a?(String) ? Time.parse(value) : value }
            envelope[:deadline_at] = deadlines.min unless deadlines.empty?
            envelope
          end

          def tasker_existing_child(key:, **)
            model = Legion::Data::Model::Task
            child = model.first(idempotency_key: model.idempotency_key_for(key))
            child ||= model.first(execution_key: key) if model.columns.include?(:execution_key)
            child&.values
          end

          def tasker_store_child(key:, values:, envelope:, context:, **)
            model = Legion::Data::Model::Task
            return { created: true, task: model.create(values).values } unless key

            parent = model[values[:parent_id]]
            raise ArgumentError, 'subtask parent does not exist' unless parent
            return if tasker_parent_stop(task: parent.values)
            return unless tasker_parent_ready?(parent: parent.values, trigger_id: envelope[:trigger_function_id], context: context)

            existing = tasker_existing_child(key: key)
            return { created: false, task: existing } if existing

            task = model.create(values.merge(idempotency_key: model.idempotency_key_for(key)))
            { created: true, task: task.values }
          end

          def tasker_deliver_child(task:, created:, **)
            if task[:status] == task_status(name: :delayed) && task[:task_delay]&.zero?
              tasker_deliver(task: task, dispatch: tasker_dispatch_from_task(task: task))
            end
            { created: created, task: task }
          end

          private

          def tasker_parent_context(parent:, context:, **)
            return context unless tasker_bound_binding(task: parent, context: context)

            context.merge(required_parent_status: context.fetch(:required_parent_status, task_status(name: :completed)))
          end
        end
      end
    end
  end
end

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
            binding = tasker_bound_binding(task: parent)
            return true unless parent[:relationship_id] || binding
            return binding.nil? if parent[:results].nil?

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
              snapshot = tasker_check_graph!(task: parent, binding: binding)
              relationships = tasker_graph_targets(graph: snapshot[:graph], trigger_id: trigger[:function_id], tenant_id: binding[:tenant_id])
              return [] if relationships.empty?

              unless tasker_bound_writes_available?
                raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: parent, reason: :graph_revision_unavailable)
              end

              return relationships
            end
            # Legacy standalone edges never grant entry to a named graph.
            rows = find_subtasks(trigger_id: trigger[:function_id])
            tasker_bound_refusal!(task: parent, reason: :chain_binding_mismatch) if rows.any? { |row| row[:chain_id] && row[:chain_id] == context[:chain_id] }

            rows.select { |row| row[:chain_id].nil? && row[:allow_new_chains] }
          end

          def tasker_create_child(relationship:, parent:, trigger:, result:, index:, depth:, context:, **)
            key = "task:#{parent[:id]}:relationship:#{relationship[:relationship_id]}:child:#{index}" if parent[:id]
            binding = tasker_bound_binding(task: parent, context: context)
            if binding
              return tasker_create_bound_child(relationship: relationship, parent: parent, trigger: trigger, result: result,
                                               index: index, depth: depth, context: context, key: key, binding: binding)
            end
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
            metadata = context.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS).except(:task_id, :message_id, :execution_token, :attempt_id,
                                                                                                 :chain_id)
            envelope = metadata.merge(relationship.slice(:relationship_id, :chain_id, :function_id, :function, :runner_class, :runner_id,
                                                         :runner_routing_key, :debug, :conditions, :transformation, :engine, :schema, :engine_options).compact)
            envelope.merge!(tasker_rule_options(edge: relationship, parent: parent))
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

          def tasker_deliver_child(task:, created:, graph_revision: nil, **)
            if task[:status] == task_status(name: :delayed) && task[:task_delay]&.zero?
              tasker_deliver(task: task, dispatch: tasker_dispatch_from_task(task: task), graph_revision: graph_revision)
            end
            { created: created, task: task }
          end

          private

          def tasker_create_bound_child(relationship:, parent:, trigger:, index:, depth:, context:, key:, **)
            binding = tasker_bound_binding(task: parent, context: context)
            snapshot = tasker_check_graph!(task: parent, binding: binding)
            graph = tasker_guard_graph(snapshot: snapshot, root_function_id: binding[:root_function_id], tenant_id: binding[:tenant_id], parent: parent)
            tasker_bound_refusal!(task: parent, reason: :graph_revision_unavailable) unless graph
            dispatch = tasker_bound_child_dispatch(relationship: relationship, parent: parent, trigger: trigger,
                                                   index: index, depth: depth, context: context, snapshot: snapshot)
            values = tasker_bound_child_values(dispatch: dispatch, parent: parent, depth: depth, key: key)
            stored = tasker_models::Task.create_bound(values: values, bound_submission_key: values[:idempotency_key],
                                                      expected_graph: graph, expected_parent: tasker_guard_task(task: parent))
            unless stored[:success]
              reason = stored[:reason] == :precondition_failed ? :admission_precondition_failed : :graph_revision_unavailable
              tasker_bound_refusal!(task: parent, reason: reason)
            end
            tasker_verify_bound_child!(task: stored[:task], values: values, binding: binding, index: index)
            tasker_deliver_child(task: stored[:task], created: stored[:created], graph_revision: binding[:graph_revision])
          end

          def tasker_bound_child_dispatch(relationship:, parent:, trigger:, index:, depth:, context:, snapshot:, **)
            binding = tasker_bound_binding(task: parent, context: context)
            edge = snapshot[:graph][:relationships].find { |row| row[:id] == relationship[:relationship_id] }
            tasker_bound_refusal!(task: parent, reason: :graph_revision_mismatch) unless edge && relationship.slice(*edge.keys) == edge
            registration = tasker_graph_registration(graph: snapshot[:graph], function_id: edge[:action_id], tenant_id: binding[:tenant_id], edge: edge)
            tasker_bound_refusal!(task: parent, reason: :target_unavailable) unless registration
            results = parent[:results].is_a?(String) ? json_load(parent[:results]) : parent[:results]
            result = results.is_a?(Array) ? results.fetch(index) : results
            envelope = tasker_child_envelope(relationship: relationship, parent: parent, trigger: trigger, result: result, depth: depth,
                                             context: tasker_bound_child_context(parent: parent, context: context))
            dispatch = { relationship_type: 'chain', child_index: index, entry_binding: binding, relationship_snapshot: edge,
                         target_revision: tasker_target_revision(registration: registration) }
            if tasker_local_edge?(edge: edge)
              options = envelope.except(:runner_routing_key, *Legion::Extensions::Tasker::LOCAL_OWNER_FIELDS)
              options.merge!(tasker_local_owner(task: parent))
              return dispatch.merge(message_type: 'local', options: options.merge(local_operation: true, tenant_id: parent[:tenant_id]))
            end

            stage = tasker_stage(envelope: envelope)
            tasker_capture_dispatch_exchange(dispatch: dispatch.merge(message_type: stage[:message_type],
                                                                      options:      envelope.merge(routing_key: stage[:routing_key])))
          end

          def tasker_bound_child_values(dispatch:, parent:, depth:, key:, **)
            edge = dispatch[:relationship_snapshot]
            options = dispatch[:options]
            status = task_status(name: :delayed)
            if dispatch[:message_type] == 'local'
              args = tasker_local_arguments(options: options, task: parent)
              status = task_status(name: :skipped) unless args
              options[:args] = args if args
            end
            { relationship_id: edge[:id], function_id: edge[:action_id], parent_id: parent[:id], master_id: options[:master_id],
              depth: depth, tenant_id: parent[:tenant_id], status: status,
              task_delay: tasker_delay_seconds(delay: edge[:delay]).ceil, payload: json_dump(dispatch),
              function_args: json_dump(options[:args]), idempotency_key: tasker_models::Task.idempotency_key_for(key) }
          end

          def tasker_bound_child_context(parent:, context:, **)
            payload = tasker_stored_payload(task: parent)
            saved = tasker_canonical_payload?(payload: payload) ? payload[:options] : {}
            args = tasker_parent_arguments(parent: parent)
            tasker_bound_refusal!(task: parent, reason: :parent_mismatch) unless args.is_a?(Hash)
            deadlines = [saved[:deadline_at], context[:deadline_at], parent[:deadline_at]].compact
            deadlines = deadlines.map { |value| value.is_a?(String) ? Time.parse(value) : value }
            inherited = saved.slice(:source, :correlation_id, :schedule_id, :occurrence_id, :definition_version)
            if payload[:message_type] == 'local'
              owners = Legion::Extensions::Tasker::LOCAL_OWNER_FIELDS
              context = context.except(*owners).merge(saved.slice(*owners))
            end
            result = context.except(:engine, :engine_options, :schema).merge(inherited).merge(original_args: args, args: args)
            result[:deadline_at] = deadlines.min unless deadlines.empty?
            result
          end

          def tasker_verify_bound_child!(task:, values:, binding:, index:, **)
            payload = tasker_stored_payload(task: task)
            original = json_load(values[:payload])
            fields = %i[relationship_id function_id parent_id master_id tenant_id depth idempotency_key]
            input = %i[function_args results]
            input += Legion::Extensions::Tasker::LOCAL_OWNER_FIELDS if original[:message_type] == 'local'
            valid = task.slice(*fields) == values.slice(*fields) && payload[:entry_binding] == binding &&
                    payload[:child_index] == index && payload[:relationship_snapshot] == original[:relationship_snapshot] &&
                    payload[:target_revision] == original[:target_revision] &&
                    payload.fetch(:options).slice(*input) == original.fetch(:options).slice(*input) &&
                    task[:function_args].is_a?(String) && json_load(task[:function_args]) == payload[:options][:args]
            tasker_bound_refusal!(task: task, reason: :idempotency_conflict) unless valid
          end

          def tasker_parent_context(parent:, context:, **)
            return context unless tasker_bound_binding(task: parent, context: context)

            context.merge(required_parent_status: context.fetch(:required_parent_status, task_status(name: :completed)), depth: parent[:depth])
          end
        end
      end
    end
  end
end

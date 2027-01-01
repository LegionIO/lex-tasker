# frozen_string_literal: true

module Legion
  module Extensions
    module Tasker
      module Helpers
        # The task-manager subscription invokes this persistence helper directly.
        # Keep it off the catalog of business functions built from runner methods.
        module TaskPersistence
          def generate_task_id(function_id:, status: task_status(name: :queued), **opts)
            values = opts.slice(:master_id, :parent_id, :relationship_id, :task_delay, :depth, :cancelled_at, :tenant_id)
                         .merge(function_id: function_id, status: status)
            values[:task_delay] = tasker_delay_seconds(delay: opts.fetch(:task_delay, opts[:delay])).ceil if opts.key?(:delay) || opts.key?(:task_delay)
            values[:payload] = tasker_persistence_payload(options: opts) if opts.key?(:payload) || opts.key?(:entry_binding)
            values[:chain_id] = opts[:chain_id] if opts.key?(:entry_binding) && opts.key?(:chain_id) && Legion::Data::Model::Task.columns.include?(:chain_id)
            values[:function_args] = opts[:args].is_a?(String) ? opts[:args] : json_dump(opts[:args]) if opts.key?(:args)
            task = Legion::Data::Model::Task.create(values)
            log.info "action=persist_task task_id=#{task.id} function_id=#{function_id} status=#{status}"
            { **task.values, success: true, task_id: task.id }
          end

          private

          def tasker_submit_scheduled(context:, key:, args:, payload:, graph:, **)
            return tasker_submit_failure(reason: :chain_admission_unavailable) unless tasker_scheduler_models

            task = tasker_models::Task[context[:task_id]]&.values
            return tasker_submit_failure(reason: :submission_unavailable) unless task
            unless tasker_submission_matches?(task: task, args: args, entry_binding: payload[:entry_binding]) &&
                   tasker_schedule_origin_matches?(task: task, context: context)
              return tasker_submit_failure(reason: :idempotency_conflict, task: task)
            end
            unless task[:status] == task_status(name: :queued) && task[:cancelled_at].nil? && task[:bound_submission_key].nil?
              return tasker_submit_failure(reason: :publication_unknown, task: task)
            end

            saved = tasker_stored_payload(task: task)
            target = %i[function_id function runner_class runner_routing_key routing_key exchange args chain_id tenant_id]
            return tasker_submit_failure(reason: :idempotency_conflict, task: task) unless saved[:options].slice(*target) == payload[:options].slice(*target)
            if saved[:target_revision] && saved[:target_revision] != payload[:target_revision]
              return tasker_submit_failure(reason: :target_mismatch, task: task)
            end

            adopted = saved.merge(target_revision: payload[:target_revision])
            result = tasker_models::Task.update_bound(expected_task: tasker_guard_task(task: task), values: { payload: json_dump(adopted) },
                                                      expected_graph: graph, bound_submission_key: key)
            return tasker_submit_guard_failure(result: result, task: task) unless result[:success]

            current = tasker_models::Task[task[:id]]&.values
            return tasker_submit_failure(reason: :submission_unavailable, task: task) unless current

            tasker_publish_root(task: current, registration: nil, created: false)
          end

          def tasker_publish_root(task:, created:, **)
            dispatch = tasker_stored_payload(task: task)
            outcome = tasker_publish_bound(task: task, dispatch: dispatch, pending: task_status(name: :queued), queued: task_status(name: :queued))
            current = tasker_models::Task[task[:id]]&.values
            return tasker_submit_failure(reason: :submission_unavailable, task: task, created: created) unless current
            return tasker_submit_failure(reason: outcome[:reason], task: current, created: created) unless outcome[:success]

            tasker_submission_receipt(task: current).merge(created: created)
          rescue Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch => e
            handle_exception(e, level: :warn, operation: :submit_bound_root, task_id: task[:id])
            tasker_submit_failure(reason: e.reason, task: tasker_models::Task[task[:id]]&.values || task, created: created)
          end

          def tasker_submit(function_id:, args:, context:, idempotency_key:, **)
            raise ArgumentError, 'context must be a Hash' unless context.is_a?(Hash)

            tasker_submission_input!(function_id: function_id, tenant_id: context[:tenant_id], idempotency_key: idempotency_key,
                                     args: args, entry_binding: context.fetch(:entry_binding, {}))
            return tasker_submit_failure(reason: :chain_binding_mismatch) if context[:task_id] && context[:source].to_s != 'scheduler'
            return tasker_submit_failure(reason: :data_unavailable) unless data_connected?

            binding = json_load(json_dump(context.fetch(:entry_binding, {})))
            args = json_load(json_dump(args))
            key = tasker_models::Task.idempotency_key_for({ tasker: idempotency_key, function_id: function_id, tenant_id: context[:tenant_id] })
            matches = tasker_submission_rows(function_id: function_id, tenant_id: context[:tenant_id], key: key)
            return tasker_submit_failure(reason: :submission_ambiguous) if matches.length > 1
            return tasker_existing_submission(task: matches.first.values, args: args, binding: binding, context: context) if matches.length == 1

            tasker_submit_new(function_id: function_id, args: args, context: context, key: key, binding: binding)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :submit_task)
            tasker_submit_failure(reason: :chain_binding_mismatch)
          end

          def tasker_existing_submission(task:, args:, binding:, context:, **)
            return tasker_submit_failure(reason: :idempotency_conflict, task: task) if context[:task_id] && context[:task_id] != task[:id]
            unless tasker_submission_matches?(task: task, args: args, entry_binding: binding)
              return tasker_submit_failure(reason: :idempotency_conflict, task: task)
            end

            tasker_submission_receipt(task: task)
          end

          def tasker_submit_new(function_id:, args:, context:, key:, binding:, **)
            mismatch = tasker_admission_mismatch(function_id: function_id, args: args, context: context, binding: binding)
            return tasker_submit_failure(reason: mismatch) if mismatch

            snapshot = tasker_graph_snapshot(chain_id: binding[:chain_id], tenant_id: binding[:tenant_id])
            return tasker_submit_failure(reason: snapshot[:reason]) unless snapshot[:success]
            return tasker_submit_failure(reason: :graph_revision_mismatch) unless snapshot[:graph_revision] == binding[:graph_revision]
            return tasker_submit_failure(reason: :chain_binding_mismatch) unless snapshot[:graph][:chain][:name] == binding[:chain_name]
            return tasker_submit_failure(reason: :chain_admission_unavailable) unless tasker_bound_writes_available?

            graph = tasker_guard_graph(snapshot: snapshot, root_function_id: function_id, tenant_id: binding[:tenant_id])
            return tasker_submit_failure(reason: :graph_revision_unavailable) unless graph

            registration = tasker_graph_registration(graph: graph, function_id: function_id, tenant_id: binding[:tenant_id])
            return tasker_submit_failure(reason: :target_unavailable) unless registration

            payload = tasker_root_payload(function_id: function_id, args: args, context: context, binding: binding, registration: registration)
            return tasker_submit_scheduled(context: context, key: key, args: args, payload: payload, graph: graph) if context[:task_id]

            values = { function_id: function_id, tenant_id: binding[:tenant_id], status: task_status(name: :queued),
                       function_args: json_dump(args), payload: json_dump(payload), idempotency_key: key }
            result = tasker_models::Task.create_bound(values: values, bound_submission_key: key, expected_graph: graph)
            return tasker_submit_guard_failure(result: result) unless result[:success]
            return tasker_existing_submission(task: result[:task], args: args, binding: binding, context: context) unless result[:created]

            tasker_publish_root(task: result[:task], registration: registration, created: true)
          end

          def tasker_admission_mismatch(function_id:, args:, context:, binding:, **)
            return :chain_binding_mismatch unless tasker_binding_shape_valid?(binding: binding)
            return :chain_binding_mismatch unless binding[:root_function_id] == function_id && binding[:tenant_id] == context[:tenant_id]
            return :chain_binding_mismatch if context.key?(:chain_id) && context[:chain_id] != binding[:chain_id]
            return :chain_binding_mismatch if %i[chain_id entry_binding].any? { |key| args.key?(key) }
            return :chain_binding_mismatch if %i[parent_id master_id relationship_id].any? { |key| context[key] }
            return :chain_binding_mismatch if context[:task_id] && !%w[scheduler].include?(context[:source].to_s)
            return :chain_binding_mismatch if context[:source].to_s == 'scheduler' && !context[:task_id].is_a?(Integer)
            return :expired if tasker_blocked_status(task: context)

            nil
          end

          def tasker_root_payload(function_id:, args:, context:, binding:, registration:, **)
            metadata = context.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS)
                              .except(:task_id, :execution_token, :attempt_id, :parent_id, :master_id, :relationship_id)
            function = registration[:function]
            runner = registration[:runner]
            extension = registration[:extension]
            route = tasker_target_route(target: runner.merge(exchange: extension[:exchange]), function: function[:name])
            destination = Legion::Transport::Exchange.declaration(name: extension[:exchange], tenant_id: binding[:tenant_id])
            options = metadata.merge(function_id: function_id, function: function[:name], runner_class: runner[:namespace], runner_id: runner[:id],
                                     runner_routing_key: route, routing_key: route, exchange: destination[:name], args: args, function_args: args,
                                     chain_id: binding[:chain_id], tenant_id: binding[:tenant_id])
            { message_type: Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic), options: options,
              entry_binding: binding, target_revision: tasker_target_revision(registration: registration) }
          end

          def tasker_submit_failure(reason:, task: nil, created: false, **)
            result = { success: false, created: created, reason: reason }
            result.merge!(task_id: task[:id], task: task, status: task[:status]) if task
            result
          end

          def tasker_submit_guard_failure(result:, task: nil, **)
            reason = result[:reason] == :precondition_failed ? :admission_precondition_failed : :chain_admission_unavailable
            tasker_submit_failure(reason: reason, task: task)
          end

          def tasker_persistence_payload(options:, **)
            unless options.key?(:entry_binding)
              return options[:payload].is_a?(String) ? options[:payload] : json_dump(options[:payload])
            end
            raise ArgumentError, 'entry_binding must be a Hash' unless options[:entry_binding].is_a?(Hash)

            payload = options[:payload].is_a?(String) ? json_load(options[:payload]) : options.fetch(:payload, {})
            raise ArgumentError, 'bound task payload must be a Hash' unless payload.is_a?(Hash)
            if payload.key?(:entry_binding) && payload[:entry_binding] != options[:entry_binding]
              raise ArgumentError, 'entry_binding conflicts with saved payload'
            end
            if %i[execution publication].any? { |key| payload.key?(key) }
              raise ArgumentError, 'a new bound task cannot inherit execution or publication evidence'
            end

            payload = payload.merge(entry_binding: options[:entry_binding])
            if payload[:options].is_a?(Hash)
              metadata = options.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS).except(:task_id, :attempt_id, :execution_token)
              payload = payload.merge(options: payload[:options].merge(metadata))
            end
            json_dump(payload)
          end
        end
      end
    end
  end
end

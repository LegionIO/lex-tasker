# frozen_string_literal: true

module Legion
  module Extensions
    module Tasker
      module Helpers
        # The task-manager subscription invokes this persistence helper directly.
        # Keep it off the catalog of business functions built from runner methods.
        module TaskPersistence
          # Only Host can resolve an origin. A Hash received over a runner boundary
          # is not proof, even when it contains a valid public graph revision.
          def submit_local_root(function_id:, args:, context:, idempotency_key:, **extra)
            unless extra.empty? && tasker_local_request?(args: args, context: context, key: idempotency_key)
              return tasker_submit_failure(reason: :chain_binding_mismatch)
            end
            unless tasker_local_dispatch_available? && Legion::Ingress.respond_to?(:with_admission)
              return tasker_submit_failure(reason: :local_dispatch_unavailable)
            end

            origin = context.fetch(:entry_binding).slice(:invocation_ref, :invocation_digest)
            Legion::Ingress.with_admission(function_id: function_id, args: args, source: 'owner', origin: origin) do |resolved|
              admitted = resolved.merge(local_operation: true)
              next tasker_submit_failure(reason: :chain_binding_mismatch) unless admitted == context

              tasker_submit(function_id: function_id, args: args, context: admitted, idempotency_key: idempotency_key, local: true)
            end
          end

          def generate_task_id(function_id:, status: task_status(name: :queued), **opts)
            return tasker_submit_failure(reason: :scheduler_owned_root) if tasker_scheduler_root?(context: opts)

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

          def tasker_local_request?(args:, context:, key:, **)
            return false unless context.is_a?(Hash) && context[:source] == 'owner' && context[:local_operation] == true
            return false unless context.key?(:tenant_id) && context[:idempotency_key] == key && context[:entry_binding].is_a?(Hash)
            return false unless context[:entry_binding].values_at(:invocation_ref, :invocation_digest).all?
            return false unless args.is_a?(Hash) && tasker_graph_value_valid?(value: args)

            controls = %i[chain_id chain_name graph_revision entry_binding tenant_id task_id parent_id master_id relationship_id
                          local_operation local_bound_task source origin invocation_ref invocation_digest]
            !args.keys.map(&:to_s).intersect?((controls + Legion::Extensions::Tasker::LOCAL_OWNER_FIELDS).map(&:to_s))
          end

          # Scheduler persists and publishes the source Task. Children can inherit its source.
          def tasker_scheduler_root?(context:, **)
            context[:source].to_s == 'scheduler' && context[:parent_id].nil? && context[:relationship_id].nil?
          end

          def tasker_publish_root(task:, **)
            dispatch = tasker_stored_payload(task: task)
            outcome = tasker_publish_bound(task: task, dispatch: dispatch, pending: task_status(name: :queued), queued: task_status(name: :queued))
            current = tasker_models::Task[task[:id]]&.values
            return tasker_submit_failure(reason: :submission_unavailable, task: task, created: true) unless current
            return tasker_submit_failure(reason: outcome[:reason], task: current, created: true) unless outcome[:success]

            receipt = tasker_submission_receipt(task: current).merge(created: true)
            receipt[:scheduled] = true if dispatch[:message_type] == 'local'
            receipt
          rescue Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch => e
            handle_exception(e, level: :warn, operation: :submit_bound_root, task_id: task[:id])
            tasker_submit_failure(reason: e.reason, task: tasker_models::Task[task[:id]]&.values || task, created: true)
          end

          def tasker_submit(function_id:, args:, context:, idempotency_key:, local: false, **)
            raise ArgumentError, 'context must be a Hash' unless context.is_a?(Hash)

            tasker_submission_input!(function_id: function_id, tenant_id: context[:tenant_id], idempotency_key: idempotency_key,
                                     args: args, entry_binding: context.fetch(:entry_binding, {}))
            return tasker_submit_failure(reason: :scheduler_owned_root) if tasker_scheduler_root?(context: context)
            return tasker_submit_failure(reason: :chain_binding_mismatch) if context[:task_id]
            return tasker_submit_failure(reason: :data_unavailable) unless data_connected?

            binding = json_load(json_dump(context.fetch(:entry_binding, {})))
            args = json_load(json_dump(args))
            key = tasker_models::Task.idempotency_key_for({ tasker: idempotency_key, function_id: function_id, tenant_id: context[:tenant_id] })
            matches = tasker_submission_rows(function_id: function_id, tenant_id: context[:tenant_id], key: key)
            return tasker_submit_failure(reason: :submission_ambiguous) if matches.length > 1

            context = context.merge(local_operation: local)
            return tasker_existing_submission(task: matches.first.values, args: args, binding: binding, context: context) if matches.length == 1

            tasker_submit_new(function_id: function_id, args: args, context: context, key: key, binding: binding)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :submit_task)
            tasker_submit_failure(reason: :chain_binding_mismatch)
          end

          def tasker_existing_submission(task:, args:, binding:, context:, **)
            local = context.fetch(:local_operation)
            if local && tasker_local_owner(task: task) != json_load(json_dump(context.slice(*Legion::Extensions::Tasker::LOCAL_OWNER_FIELDS)))
              return tasker_submit_failure(reason: :idempotency_conflict)
            end
            unless tasker_submission_matches?(task: task, args: args, entry_binding: binding, local: local)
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

            local = context.fetch(:local_operation)
            graph = tasker_guard_graph(snapshot: snapshot, root_function_id: function_id, tenant_id: binding[:tenant_id], local_root: local)
            return tasker_submit_failure(reason: :graph_revision_unavailable) unless graph

            registration = tasker_graph_registration(graph: graph, function_id: function_id, tenant_id: binding[:tenant_id], local_root: local)
            return tasker_submit_failure(reason: :target_unavailable) unless registration

            payload = tasker_root_payload(function_id: function_id, args: args, context: context, binding: binding, registration: registration)
            values = { function_id: function_id, tenant_id: binding[:tenant_id], status: task_status(name: :queued),
                       function_args: json_dump(args), payload: json_dump(payload), idempotency_key: key }
            result = tasker_models::Task.create_bound(values: values, bound_submission_key: key, expected_graph: graph)
            return tasker_submit_guard_failure(result: result) unless result[:success]
            return tasker_existing_submission(task: result[:task], args: args, binding: binding, context: context) unless result[:created]

            tasker_publish_root(task: result[:task])
          end

          def tasker_admission_mismatch(function_id:, args:, context:, binding:, **)
            return :chain_binding_mismatch unless tasker_binding_shape_valid?(binding: binding)
            return :chain_binding_mismatch unless binding[:root_function_id] == function_id && binding[:tenant_id] == context[:tenant_id]
            return :chain_binding_mismatch if context.key?(:chain_id) && context[:chain_id] != binding[:chain_id]
            return :chain_binding_mismatch if %i[chain_id entry_binding].any? { |key| args.key?(key) }
            return :chain_binding_mismatch if %i[parent_id master_id relationship_id].any? { |key| context[key] }
            return :expired if tasker_blocked_status(task: context)

            nil
          end

          def tasker_root_payload(function_id:, args:, context:, binding:, registration:, **)
            metadata = context.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS)
                              .except(:task_id, :execution_token, :attempt_id, :parent_id, :master_id, :relationship_id)
            function = registration[:function]
            runner = registration[:runner]
            options = metadata.merge(function_id: function_id, function: function[:name], runner_class: runner[:namespace], runner_id: runner[:id],
                                     args: args, function_args: args, chain_id: binding[:chain_id], tenant_id: binding[:tenant_id])
            payload = { entry_binding: binding, target_revision: tasker_target_revision(registration: registration) }
            if context[:local_operation]
              options.merge!(context.slice(*Legion::Extensions::Tasker::LOCAL_OWNER_FIELDS))
              return payload.merge(message_type: 'local', options: options.merge(local_operation: true))
            end

            extension = registration[:extension]
            route = tasker_target_route(target: runner.merge(exchange: extension[:exchange]), function: function[:name])
            destination = Legion::Transport::Exchange.declaration(name: extension[:exchange], tenant_id: binding[:tenant_id])
            payload.merge(message_type: Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic),
                          options:      options.merge(runner_routing_key: route, routing_key: route, exchange: destination[:name]))
          end

          def tasker_submit_failure(reason:, task: nil, created: false, **)
            result = { success: false, created: created, reason: reason }
            result.merge!(task_id: task[:id], task: task, status: task[:status]) if task
            result
          end

          def tasker_submit_guard_failure(result:, **)
            reason = result[:reason] == :precondition_failed ? :admission_precondition_failed : :chain_admission_unavailable
            tasker_submit_failure(reason: reason)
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

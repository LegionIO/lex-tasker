# frozen_string_literal: true

module Legion
  module Extensions
    module Tasker
      module Helpers
        module LocalDispatch
          private

          def tasker_location_matches?(task:, edge:, dispatch:, **)
            return dispatch[:message_type] != 'local' unless tasker_local_edge?(edge: edge)

            dispatch[:message_type] == 'local' && !edge[:chain_id].nil? && !task[:parent_id].nil?
          end

          def tasker_local_edge?(edge:, **)
            options = edge[:options]
            return false if options.nil? || options.to_s.strip.empty?

            options = json_load(options) if options.is_a?(String)
            return false unless options.is_a?(Hash) && options.key?(:local_operation)
            return options[:local_operation] if [true, false].include?(options[:local_operation])

            tasker_bound_refusal!(task: { relationship_id: edge[:id] }, reason: :invalid_local_operation)
          end

          # The optional stage clients only evaluate saved rules. No stage publishes local work.
          def tasker_local_arguments(options:, task:, **)
            # Derive inputs only from the committed parent, including on delayed revalidation.
            input = options.slice(:results, :function_args).merge(args: options[:results])
            return unless tasker_local_condition?(conditions: options[:conditions], input: input, task: task)

            args = options[:results]
            if tasker_template_present?(template: options[:transformation], engine: options[:engine])
              unless options[:engine] == 'jsonpath' && defined?(Legion::Extensions::Transformer::Client)
                tasker_bound_refusal!(task: task, reason: :transformer_unavailable)
              end
              outcome = Legion::Extensions::Transformer::Client.new.transform(
                payload: input, transformation: options[:transformation], engine: options[:engine],
                schema: options[:schema], engine_options: options.fetch(:engine_options, {})
              )
              tasker_bound_refusal!(task: task, reason: :transformation_failed) unless outcome[:success] == true
              args = outcome[:result]
            end
            tasker_bound_refusal!(task: task, reason: :invalid_local_arguments) unless args.is_a?(Hash)
            args
          end

          def tasker_local_condition?(conditions:, input:, task:, **)
            return true unless tasker_template_present?(template: conditions)

            # Standalone Conditioner 0.3.5 lacks strict bound-rule validation.
            unless defined?(Legion::Extensions::Conditioner::ConfigurationError) && defined?(Legion::Extensions::Conditioner::Condition) &&
                   Legion::Extensions::Conditioner::Condition.public_method_defined?(:validate_configuration!) &&
                   Legion::Extensions::Conditioner::Condition.public_method_defined?(:decision_trace)
              tasker_bound_refusal!(task: task, reason: :conditioner_unavailable)
            end

            begin
              condition = Legion::Extensions::Conditioner::Condition.new(conditions: conditions, values: input)
              condition.validate_configuration!(require_objects: true)
              valid = condition.decision_trace[:valid]
              return valid if [true, false].include?(valid)
            rescue Legion::Extensions::Conditioner::ConfigurationError, Legion::JSON::ParseError, RegexpError => e
              handle_exception(e, level: :warn, operation: :local_condition, task_id: task[:id])
            end
            tasker_bound_refusal!(task: task, reason: :invalid_local_condition)
          end

          def tasker_local_dispatch_available?(**)
            defined?(Legion::Dispatch) && Legion::Dispatch.respond_to?(:submit) &&
              defined?(Legion::Ingress) && Legion::Ingress.respond_to?(:run_admitted_local_root)
          end

          def tasker_local_owner(task:, **)
            payload = tasker_stored_payload(task: task)
            return {} unless tasker_canonical_payload?(payload: payload)

            owner = payload[:options].slice(*Legion::Extensions::Tasker::LOCAL_OWNER_FIELDS)
            return owner if payload[:message_type] == 'local'

            owner.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS)
          end

          def tasker_validate_local!(task:, dispatch:, graph:, parent:, **)
            tasker_bound_refusal!(task: task, reason: :local_dispatch_unavailable) unless tasker_local_dispatch_available?
            endpoint = tasker_graph_registration(graph: graph, function_id: task[:function_id], tenant_id: task[:tenant_id],
                                                 edge: dispatch[:relationship_snapshot], local_root: parent.nil?)
            options = dispatch[:options]
            unless endpoint && tasker_target_revision(registration: endpoint) == dispatch[:target_revision] &&
                   options[:runner_id] == endpoint[:runner][:id] && options[:runner_class] == endpoint[:runner][:namespace] &&
                   options[:function] == endpoint[:function][:name] && options[:function_id] == task[:function_id]
              tasker_bound_refusal!(task: task, reason: :target_mismatch)
            end
            return tasker_validate_local_input!(task: task, dispatch: dispatch, parent: parent) if parent

            return if task[:status] == task_status(name: :queued) && tasker_local_root_matches?(task: task, dispatch: dispatch)

            tasker_bound_refusal!(task: task, reason: :chain_binding_mismatch)
          end

          def tasker_local_root_matches?(task:, dispatch:, **)
            return false unless task.values_at(:parent_id, :master_id, :relationship_id).all?(&:nil?)
            return false unless task[:bound_submission_key] && task[:bound_submission_key] == task[:idempotency_key]
            return false unless dispatch.keys.sort == %i[entry_binding message_type options target_revision]

            binding = dispatch[:entry_binding]
            options = dispatch[:options]
            return false unless binding[:invocation_ref] && binding[:invocation_digest] && options[:source] == 'owner'
            return false unless options[:local_operation] == true && options[:chain_id] == binding[:chain_id]
            return false if options.keys.intersect?(%i[exchange routing_key runner_routing_key parent_id master_id relationship_id])
            return false unless options[:function_id] == task[:function_id] && options[:tenant_id] == task[:tenant_id]

            options[:args] == options[:function_args] && options[:args] == json_load(task[:function_args])
          end

          def tasker_validate_local_input!(task:, dispatch:, parent:, **)
            options = dispatch[:options]
            key = "task:#{parent[:id]}:relationship:#{task[:relationship_id]}:child:#{dispatch[:child_index]}"
            fields = %i[parent_id master_id relationship_id tenant_id depth]
            unless task[:bound_submission_key] == tasker_models::Task.idempotency_key_for(key) &&
                   task[:master_id] == (parent[:master_id] || parent[:id]) && task[:depth] == parent[:depth] + 1 &&
                   options.slice(*fields) == task.slice(*fields) && options[:trigger_function_id] == parent[:function_id] &&
                   options.slice(*Legion::Extensions::Tasker::LOCAL_OWNER_FIELDS) == tasker_local_owner(task: parent) &&
                   options[:function_args] == tasker_parent_arguments(parent: parent) &&
                   task[:function_args].is_a?(String) && options[:args] == json_load(task[:function_args])
              tasker_bound_refusal!(task: task, reason: :parent_mismatch)
            end
            return if tasker_local_arguments(options: options, task: task) == options[:args]

            tasker_bound_refusal!(task: task, reason: :input_mismatch)
          end

          def tasker_submit_local(task:, **)
            accepted = Legion::Dispatch.submit { tasker_run_local(task: task) }
            return { success: true, sent: true } if accepted == true

            tasker_reject_local!(task: task) if accepted == false
            tasker_bound_refusal!(task: task, reason: :local_dispatch_unknown)
          rescue Concurrent::RejectedExecutionError => e
            handle_exception(e, level: :warn, operation: :local_dispatch, task_id: task[:id])
            tasker_reject_local!(task: task)
          end

          def tasker_reject_local!(task:, **)
            # Only relationship children are eligible for delayed delivery.
            status = task[:parent_id] ? :delayed : :blocked
            restored = tasker_compare_task(task: task, values: { status: task_status(name: status) })
            reason = restored[:changed] ? :local_dispatch_rejected : :local_dispatch_unknown
            tasker_bound_refusal!(task: task, reason: reason)
          end

          def tasker_run_local(task:, **)
            current = tasker_models::Task[task[:id]]&.values
            unless current && tasker_guard_task(task: current) == tasker_guard_task(task: task)
              log.warn "action=local_dispatch task_id=#{task[:id]} status=changed"
              return
            end

            dispatch = current[:parent_id] ? tasker_dispatch_from_task(task: current) : tasker_stored_payload(task: current)
            prepared = tasker_prepare_bound(task: current, dispatch: dispatch)
            tasker_bound_refusal!(task: current, reason: prepared[:reason]) unless prepared[:success]
            result = Legion::Ingress.run_admitted_local_root(task_id: task[:id], args: dispatch[:options][:args])
            log.warn "action=local_dispatch task_id=#{task[:id]} status=unconfirmed" unless result.is_a?(Hash) && result[:success] == true
            result
          end
        end
      end
    end
  end
end

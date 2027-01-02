# frozen_string_literal: true

module Legion
  module Extensions
    module Tasker
      module Helpers
        module DelayedDispatch
          DISPATCH_FIELDS = (Legion::Extensions::Tasker::PAYLOAD_METADATA + %i[event_key message_type relationship_type options]).freeze
          MESSAGE_FIELDS = (Legion::Transport::Task::Protocol::METADATA_FIELDS +
                            %i[runner_id routing_key exchange type conditions transformation args function_args results]).freeze
          LOCAL_MESSAGE_FIELDS = (MESSAGE_FIELDS + [:local_operation] + Legion::Extensions::Tasker::LOCAL_OWNER_FIELDS).uniq.freeze
          HISTORICAL_FIELDS = (MESSAGE_FIELDS + %i[relationship_type delay options payload status success debug allow_new_chains
                                                   trigger_id action_id namespace queue]).freeze
          PARENT_FIELDS = (MESSAGE_FIELDS + %i[result original_args required_parent_status polling task_protocol_version success status]).freeze

          def tasker_canonical_payload?(payload:, **)
            payload.is_a?(Hash) && payload.key?(:message_type) && payload[:options].is_a?(Hash)
          end

          def tasker_stored_payload(task:, **)
            payload = task[:payload]
            payload.is_a?(String) ? json_load(payload) : payload
          end

          def tasker_stored_delay(task:, payload:, **)
            delays = [task[:task_delay]]
            delays << payload[:delay] if payload.is_a?(Hash) && !tasker_canonical_payload?(payload: payload)
            delays.compact.map { |delay| tasker_delay_seconds(delay: delay) }.max || tasker_delay_seconds(delay: nil)
          end

          def tasker_dispatch_from_task(task:, payload: tasker_stored_payload(task: task), **)
            if payload.is_a?(Hash) && payload.key?(:entry_binding) && !tasker_canonical_payload?(payload: payload)
              raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: task, reason: :unsupported_dispatch)
            end

            return tasker_canonical_dispatch(task: task, payload: payload) if tasker_canonical_payload?(payload: payload)

            raise ArgumentError, "task #{task[:id]} has invalid dispatch options" if payload.is_a?(Hash) && payload.key?(:message_type)

            envelope = if task[:relationship_id] || (payload.is_a?(Hash) && payload.key?(:runner_routing_key))
                         tasker_historical_child(task: task, snapshot: payload)
                       else
                         tasker_delayed_invocation(task: task, payload: payload)
                       end
            stage = tasker_stage(envelope: envelope)
            { message_type: stage[:message_type], options: envelope.merge(routing_key: stage[:routing_key]) }
          end

          def tasker_historical_child(task:, snapshot:, **)
            parent = tasker_historical_parent(task: task, snapshot: snapshot)
            metadata = parent.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS).except(:message_id)
            rules = snapshot.fetch_values(:conditions, :transformation)
            envelope = metadata.merge(snapshot.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS, :results, :runner_id))
                               .except(:execution_token, :attempt_id)
            envelope[:conditions], envelope[:transformation] = rules
            envelope[:tenant_id] ||= task[:tenant_id] if task[:tenant_id]
            original = snapshot[:function_args] || parent[:original_args] || parent[:function_args] || parent.fetch(:args, {})
            original = json_load(original) if original.is_a?(String)
            raise ArgumentError, "task #{task[:id]} has invalid function_args" unless original.is_a?(Hash)

            results = snapshot.fetch(:results)
            envelope.merge!(task.slice(:relationship_id, :function_id, :parent_id, :master_id))
            deadline = tasker_historical_deadline(task: task, snapshot: snapshot, parent: parent)
            envelope[:deadline_at] = deadline if deadline
            envelope.merge!(snapshot[:options].slice(:schema, :engine_options)) if snapshot[:options]
            if snapshot[:routing_key] && snapshot[:routing_key] != tasker_stage(envelope: envelope)[:routing_key]
              raise ArgumentError, "task #{task[:id]} has conflicting target route"
            end

            envelope.merge(task_id: task[:id], function_args: original, args: results.is_a?(Hash) ? results : original,
                           depth: snapshot.fetch(:depth, task[:depth]))
          end

          def tasker_historical_type!(task:, snapshot:, **)
            return if !snapshot.key?(:relationship_type) || snapshot[:relationship_type] == 'chain'

            raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: task, reason: :unsupported_relationship_type)
          end

          def tasker_historical_deadline(task:, snapshot:, parent:, **)
            [task[:deadline_at], snapshot[:deadline_at], parent[:deadline_at]].compact.map do |value|
              value.is_a?(String) ? Time.parse(value) : value
            end.min
          end

          def tasker_delayed_invocation(task:, payload:, **)
            # CLI jobs have no relationship snapshot. The target is the registered function.
            function = Legion::Data::Model::Function[task[:function_id]]
            raise ArgumentError, "task #{task[:id]} missing delayed function" unless function

            runner = function.runner
            target = runner.values.merge(exchange: runner.extension[:exchange])
            route = tasker_target_route(target: target, function: function[:name])
            args = task[:function_args] || payload || {}
            args = json_load(args) if args.is_a?(String)
            raise ArgumentError, "task #{task[:id]} has invalid function_args" unless args.is_a?(Hash)

            task.slice(:function_id, :parent_id, :master_id, :depth, :tenant_id).compact.merge(
              task_id: task[:id], runner_id: runner.id, runner_class: runner[:namespace], runner_routing_key: route,
              function: function[:name], args: args, function_args: args
            )
          end

          def tasker_delayed_work(task:, now:, payload: tasker_stored_payload(task: task), **)
            parent = { status: task[:parent_status], cancelled_at: task[:parent_cancelled_at], deadline_at: task[:parent_deadline_at] }
            blocked = tasker_blocked_status(task: task, now: now)
            blocked ||= tasker_blocked_status(task: parent, now: now) if task[:parent_id]
            return [blocked, nil] if blocked

            if payload.is_a?(Hash)
              canonical = tasker_canonical_payload?(payload: payload)
              blocked = tasker_blocked_status(task: canonical ? payload[:options] : payload, now: now)
              blocked ||= tasker_blocked_status(task: payload[:payload], now: now) if !canonical && payload[:payload].is_a?(Hash)
            end
            [blocked, payload]
          end

          private

          def tasker_canonical_dispatch(task:, payload:, **)
            options = payload[:options]
            tasker_supported_fields!(task: task, fields: payload, allowed: DISPATCH_FIELDS)
            local = payload[:message_type] == 'local'
            tasker_supported_fields!(task: task, fields: options, allowed: local ? LOCAL_MESSAGE_FIELDS : MESSAGE_FIELDS)
            tasker_historical_type!(task: task, snapshot: payload)
            tasker_validate_envelope!(task: task, options: options, local: local)
            binding = tasker_bound_binding(task: task, context: options, payload: payload)
            if local
              unless binding && task[:parent_id] && task[:relationship_id] && options[:local_operation] == true &&
                     payload[:relationship_snapshot].is_a?(Hash) && !options.keys.intersect?(%i[routing_key exchange runner_routing_key])
                tasker_bound_refusal!(task: task, reason: :chain_binding_mismatch)
              end
              return payload.merge(options: options.merge(task_id: task[:id]))
            end
            stage = tasker_stage(envelope: options.merge(runner_routing_key: options.fetch(:runner_routing_key, options[:routing_key])))
            unless payload[:message_type] == stage[:message_type] && options[:routing_key] == stage[:routing_key]
              raise ArgumentError, "task #{task[:id]} has conflicting target stage"
            end

            payload.merge(options: options.merge(task_id: task[:id]))
          end

          def tasker_historical_parent(task:, snapshot:, **)
            raise ArgumentError, "task #{task[:id]} has no stored dispatch envelope" unless snapshot.is_a?(Hash)

            %i[function runner_class runner_routing_key].each do |field|
              raise ArgumentError, "task #{task[:id]} missing historical #{field}" if snapshot[field].to_s.strip.empty?
            end
            raise ArgumentError, "task #{task[:id]} has conflicting target IDs" if snapshot[:function_id] && snapshot[:function_id] != task[:function_id]

            required = %i[payload conditions transformation results delay]
            missing = required - snapshot.keys
            raise ArgumentError, "task #{task[:id]} missing historical #{missing.first}" unless missing.empty?

            parent = snapshot[:payload]
            raise ArgumentError, "task #{task[:id]} has invalid parent arguments" unless parent.is_a?(Hash)

            tasker_supported_fields!(task: task, fields: snapshot, allowed: HISTORICAL_FIELDS)
            tasker_supported_fields!(task: task, fields: parent, allowed: PARENT_FIELDS)
            tasker_supported_fields!(task: task, fields: snapshot[:options], allowed: %i[status deadline_at schema engine_options]) if snapshot[:options]
            tasker_historical_type!(task: task, snapshot: snapshot)
            tasker_validate_lineage!(task: task, options: snapshot.merge(tenant_id: snapshot[:tenant_id] || parent[:tenant_id] || task[:tenant_id]))
            if (parent[:task_id] && parent[:task_id] != task[:parent_id]) ||
               [task[:tenant_id], snapshot[:tenant_id], parent[:tenant_id]].compact.uniq.length > 1
              raise ArgumentError, "task #{task[:id]} has conflicting parent identity"
            end

            parent
          end

          def tasker_supported_fields!(task:, fields:, allowed:, **)
            return if fields.is_a?(Hash) && (fields.keys - allowed).empty?

            tasker_bound_refusal!(task: task, reason: :unsupported_relationship_type)
          end

          def tasker_validate_lineage!(task:, options:, **)
            conflict = options[:task_id] && options[:task_id] != task[:id]
            conflict ||= %i[parent_id master_id relationship_id].any? { |key| options.key?(key) && options[key] != task[key] }
            conflict ||= task[:tenant_id] && options[:tenant_id] != task[:tenant_id]
            raise ArgumentError, "task #{task[:id]} has conflicting target identity" if conflict
          end

          def tasker_validate_envelope!(task:, options:, local: false, **)
            tasker_validate_lineage!(task: task, options: options)
            required = local ? %i[function runner_class] : %i[function runner_class routing_key]
            unless options[:function_id] == task[:function_id] && options[:args].is_a?(Hash) &&
                   required.all? { |key| options[key].is_a?(String) && !options[key].strip.empty? }
              raise ArgumentError, "task #{task[:id]} has incomplete or conflicting target"
            end

            stored = task[:function_args]
            stored = json_load(stored) if stored.is_a?(String)
            return unless stored && stored != options[:args]

            raise ArgumentError, "task #{task[:id]} has conflicting target arguments"
          end
        end
      end
    end
  end
end

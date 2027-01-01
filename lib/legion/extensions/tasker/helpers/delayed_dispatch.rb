# frozen_string_literal: true

module Legion
  module Extensions
    module Tasker
      module Helpers
        module DelayedDispatch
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

            if tasker_canonical_payload?(payload: payload)
              # 0.4.0 envelopes can also carry an event key. Only the message goes to Transport.
              payload.fetch(:message_type)
              raise ArgumentError, "task #{task[:id]} has conflicting target IDs" if payload[:options][:function_id] != task[:function_id]

              return payload.merge(options: payload[:options].merge(task_id: task[:id]))
            end

            envelope = if task[:relationship_id] || (payload.is_a?(Hash) && payload.key?(:runner_routing_key))
                         tasker_historical_child(task: task, snapshot: payload)
                       else
                         tasker_delayed_invocation(task: task, payload: payload)
                       end
            stage = tasker_stage(envelope: envelope)
            { message_type: stage[:message_type], options: envelope.merge(routing_key: stage[:routing_key]) }
          end

          def tasker_historical_child(task:, snapshot:, **)
            raise ArgumentError, "task #{task[:id]} has no stored dispatch envelope" unless snapshot.is_a?(Hash)

            %i[function runner_class runner_routing_key].each do |field|
              raise ArgumentError, "task #{task[:id]} missing historical #{field}" if snapshot[field].to_s.strip.empty?
            end
            raise ArgumentError, "task #{task[:id]} has conflicting target IDs" if snapshot[:function_id] && snapshot[:function_id] != task[:function_id]

            parent = snapshot.fetch(:payload)
            raise ArgumentError, "task #{task[:id]} has invalid parent arguments" unless parent.is_a?(Hash)

            metadata = parent.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS).except(:message_id)
            rules = snapshot.fetch_values(:conditions, :transformation)
            envelope = metadata.merge(snapshot.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS, :results, :runner_id))
                               .except(:execution_token, :attempt_id)
            envelope[:conditions], envelope[:transformation] = rules
            original = snapshot[:function_args] || parent[:original_args] || parent[:function_args] || parent.fetch(:args, {})
            original = json_load(original) if original.is_a?(String)
            raise ArgumentError, "task #{task[:id]} has invalid function_args" unless original.is_a?(Hash)

            results = snapshot.fetch(:results)
            envelope.merge!(task.slice(:relationship_id, :function_id, :parent_id, :master_id))
            deadline = tasker_historical_deadline(task: task, snapshot: snapshot, parent: parent)
            envelope[:deadline_at] = deadline if deadline
            tasker_historical_type!(task: task, snapshot: snapshot)

            envelope.merge(task_id: task[:id], function_args: original, args: results.is_a?(Hash) ? results : original,
                           depth: snapshot.fetch(:depth, task[:depth]))
          end

          def tasker_historical_type!(task:, snapshot:, **)
            return unless snapshot[:relationship_type] && snapshot[:relationship_type] != 'chain'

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
        end
      end
    end
  end
end

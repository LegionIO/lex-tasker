# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_finder'

module Legion
  module Extensions
    module Tasker
      module Runners
        module CheckSubtask
          extend self

          include Legion::Extensions::Tasker::Helpers::TaskFinder

          def check_subtasks(runner_class:, function:, **opts)
            trigger = find_trigger(runner_class: runner_class, function: function)
            return { success: true, subtasks: 0, created: 0 } unless trigger

            parent = tasker_parent(task_id: opts[:task_id])
            blocked = tasker_parent_stop(task: parent) || tasker_parent_stop(task: opts)
            return { success: true, subtasks: 0, created: 0, status: blocked } if blocked

            relationships = find_subtasks(trigger_id: trigger[:function_id]).select do |relationship|
              relationship[:allow_new_chains] || (relationship[:chain_id] && relationship[:chain_id] == opts[:chain_id])
            end
            results = opts.fetch(:result) { opts.fetch(:results, opts.fetch(:args, {})) }
            results = [results] unless results.is_a?(Array)
            opts[:original_args] ||= opts.fetch(:function_args, opts.fetch(:args, {}))
            depth = tasker_child_depth(parent: parent, context: opts, count: relationships.length * results.length)

            children = relationships.flat_map do |relationship|
              results.each_with_index.filter_map do |result, index|
                tasker_create_child(relationship: relationship, parent: parent, trigger: trigger,
                                    result: result, index: index, depth: depth, context: opts)
              end
            end
            { success: true, subtasks: children.length, created: children.count { |child| child[:created] },
              task_ids: children.map { |child| child[:task][:id] } }
          end

          private

          def tasker_parent(task_id:)
            # Poll and untracked Runner invocations legitimately have no parent.
            return { depth: 0 } if task_id.nil?

            parent = Legion::Data::Model::Task[task_id]
            raise ArgumentError, 'subtask parent does not exist' unless parent

            parent.values
          end

          def tasker_parent_stop(task:)
            blocked = tasker_blocked_status(task: task)
            return blocked if blocked

            status = task[:status]
            return unless task_terminal_status?(status: status)
            return if [task_status(name: :completed), 'complete', 'completed'].include?(status)

            status
          end

          def tasker_child_depth(parent:, context:, count:)
            policy = settings.fetch(:execution)
            depth = [Integer(parent[:depth]), Integer(context.fetch(:depth, parent[:depth]))].max + 1
            raise ArgumentError, 'task chain depth exceeds configured maximum' if depth > policy.fetch(:max_depth)
            raise ArgumentError, 'task fanout exceeds configured maximum' if count > policy.fetch(:max_fanout)

            depth
          end

          def tasker_create_child(relationship:, parent:, trigger:, result:, index:, depth:, context:)
            key = "task:#{parent[:id]}:relationship:#{relationship[:relationship_id]}:child:#{index}" if parent[:id]
            existing = tasker_existing_child(key: key) if key
            return tasker_deliver_child(task: existing, created: false) if existing

            delay = tasker_delay_seconds(delay: relationship[:delay])
            evaluation = tasker_evaluate_synapse(relationship: relationship, payload: result, evaluation_key: key, original_args: context[:original_args])
            if evaluation[:wrapped]
              return unless evaluation[:allowed]

              result = evaluation.fetch(:result)
              raise ArgumentError, 'synapse output must be a Hash for task dispatch' unless result.is_a?(Hash)

              relationship = relationship.except(:conditions, :transformation, :engine, :engine_options)
            end

            envelope = tasker_child_envelope(relationship: relationship, parent: parent, trigger: trigger, result: result, depth: depth, context: context)
            envelope = envelope.except(:engine, :engine_options) if evaluation[:wrapped]
            envelope[:synapse_signal_id] = evaluation[:signal_id] if evaluation[:wrapped] && evaluation[:signal_id]
            stage = tasker_stage(envelope: envelope)
            envelope[:routing_key] = stage[:routing_key]
            values = {
              relationship_id: relationship[:relationship_id], function_id: relationship[:function_id],
              parent_id: parent[:id], master_id: envelope[:master_id], depth: depth,
              status: task_status(name: :delayed), task_delay: delay.ceil,
              payload: json_dump({ message_type: stage[:message_type], options: envelope }), function_args: json_dump(envelope[:args])
            }
            child = tasker_store_child(key: key, values: values, envelope: envelope)
            tasker_deliver_child(**child) if child
          end

          def tasker_evaluate_synapse(relationship:, payload:, evaluation_key:, original_args:)
            # Synapse is an optional extension. Unwrapped relationships use the ordinary stages.
            return { wrapped: false } unless defined?(Legion::Extensions::Synapse::Integration)

            Legion::Extensions::Synapse::Integration.evaluate_relationship(
              relationship_id: relationship[:relationship_id], payload: payload, evaluation_key: evaluation_key, original_args: original_args
            )
          end

          def tasker_child_envelope(relationship:, parent:, trigger:, result:, depth:, context:)
            metadata = context.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS).except(:task_id, :message_id)
            envelope = metadata.merge(relationship.slice(:relationship_id, :chain_id, :function_id, :function, :runner_class, :runner_id,
                                                         :runner_routing_key, :debug, :conditions, :transformation, :engine, :schema, :engine_options).compact)
            original = context[:original_args]
            envelope.merge!(args: result.is_a?(Hash) ? result : context.fetch(:args, original), results: result, function_args: original,
                            parent_id: parent[:id], master_id: parent[:master_id] || context[:master_id] || parent[:id], depth: depth,
                            trigger_runner_id: trigger[:runner_id], trigger_function_id: trigger[:function_id])
            deadlines = [parent[:deadline_at], context[:deadline_at]].compact.map { |value| value.is_a?(String) ? Time.parse(value) : value }
            envelope[:deadline_at] = deadlines.min unless deadlines.empty?
            envelope
          end

          def tasker_existing_child(key:)
            model = Legion::Data::Model::Task
            child = model.first(idempotency_key: model.idempotency_key_for(key))
            child ||= model.first(execution_key: key) if model.columns.include?(:execution_key)
            child&.values
          end

          def tasker_store_child(key:, values:, envelope:)
            model = Legion::Data::Model::Task
            delayed_signal = values[:task_delay].positive? && envelope[:synapse_signal_id]
            return { created: true, task: model.create(values).values } unless key || delayed_signal

            # Evaluate before this transaction and publish after it. A cancelled
            # delayed task can be reconciled only if the signal already names it.
            options = model.db.database_type == :sqlite ? { mode: :immediate } : {}
            model.db.transaction(savepoint: true, **options) do
              if key
                parent = model.where(id: values[:parent_id]).for_update.first
                raise ArgumentError, 'subtask parent does not exist' unless parent
                next if tasker_parent_stop(task: parent.values)

                existing = tasker_existing_child(key: key)
                next { created: false, task: existing } if existing

                values[:idempotency_key] = model.idempotency_key_for(key)
              end

              task = model.create(values)
              tasker_attach_synapse(options: envelope, task_id: task.id) if delayed_signal
              { created: true, task: task.values }
            end
          end

          def tasker_deliver_child(task:, created:)
            if task[:status] == task_status(name: :delayed) && task[:task_delay]&.zero?
              tasker_deliver(task: task, dispatch: tasker_dispatch_from_task(task: task))
            end
            { created: created, task: task }
          end
        end
      end
    end
  end
end

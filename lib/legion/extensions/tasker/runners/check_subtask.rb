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
            unless tasker_parent_ready?(parent: parent, trigger_id: trigger[:function_id], context: opts)
              return { success: false, subtasks: 0, created: 0, reason: :parent_mismatch }
            end

            relationships = tasker_relationships(trigger: trigger, parent: parent, context: opts)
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

          def tasker_parent_ready?(parent:, trigger_id:, context:)
            return true unless context.key?(:required_parent_status)
            return false unless context[:required_parent_status] == task_status(name: :completed)
            return false unless parent[:id] && parent[:function_id] == trigger_id
            return false unless tasker_execution_matches?(task: parent, token: context[:execution_token], attempt_id: context[:attempt_id],
                                                          tenant_id: context[:tenant_id])

            # Updates and checks travel on separate queues. Only the subscription
            # can request bounded redelivery when the check arrives first.
            raise "Task #{parent[:id]} is awaiting completion" unless task_terminal_status?(status: parent[:status])

            parent[:status] == context[:required_parent_status] && tasker_result_matches?(parent: parent, context: context)
          end

          def tasker_result_matches?(parent:, context:)
            # Relationship children can persist their full public result.
            # Review sources instead persist selected fields, checked below.
            return true unless parent[:relationship_id] && parent[:results]
            return false if context[:gaia_private]

            result = context.fetch(:result) { context[:results] }
            return false unless result.is_a?(Hash)

            json_load(parent[:results]) == json_load(json_dump(result))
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
            mismatch = parent[:id] && parent[:tenant_id] != context[:tenant_id]
            existing = tasker_existing_child(key: key) if key
            return tasker_reuse_child(task: existing, mismatch: mismatch, type: relationship[:relationship_type]) if existing

            return if tasker_prior_review?(parent: parent, relationship: relationship)

            delay = tasker_delay_seconds(delay: relationship[:delay])
            input = tasker_relationship_input(relationship: relationship, parent: parent, result: result, context: context)
            evaluation = tasker_evaluate_synapse(relationship: relationship, evaluation_key: key, input: input, mismatch: mismatch)
            return unless evaluation

            if evaluation[:wrapped]
              result = evaluation.fetch(:result)
              raise ArgumentError, 'synapse output must be a Hash for task dispatch' unless result.is_a?(Hash)

              relationship = relationship.except(:conditions, :transformation, :engine, :engine_options)
            end

            envelope = tasker_child_envelope(relationship: relationship, parent: parent, trigger: trigger, result: result, depth: depth, context: context)
            envelope = envelope.except(:engine, :engine_options) if evaluation[:wrapped]
            envelope[:synapse_signal_id] = evaluation[:signal_id] if evaluation[:wrapped] && evaluation[:signal_id]
            dispatch = tasker_child_dispatch(relationship: relationship, envelope: envelope, delay: delay)
            values = {
              relationship_id: relationship[:relationship_id], function_id: relationship[:function_id],
              parent_id: parent[:id], master_id: envelope[:master_id], depth: depth,
              status: task_status(name: :delayed), task_delay: delay.ceil,
              payload: json_dump(dispatch), function_args: json_dump(envelope[:args])
            }
            values[:tenant_id] = parent[:tenant_id] if evaluation[:wrapped] && parent[:id]
            child = tasker_store_child(key: key, values: values, envelope: envelope, context: context, type: dispatch[:relationship_type])
            tasker_deliver_child(**child, type: dispatch[:relationship_type]) if child
          end

          def tasker_prior_review?(parent:, relationship:)
            return false unless relationship[:relationship_type] == 'synapse_review'

            Legion::Data::Model::Task.where(parent_id: parent[:id], relationship_id: relationship[:relationship_id]).any?
          end

          def tasker_child_dispatch(relationship:, envelope:, delay:)
            stage = tasker_stage(envelope: envelope)
            envelope[:routing_key] = stage[:routing_key]
            dispatch = { message_type: stage[:message_type], options: envelope }
            dispatch[:relationship_type] = relationship[:relationship_type] if tasker_measured?(relationship: relationship)
            # Only a reservation created here can be resumed by the delayed worker.
            dispatch[:review_cutoff] = review_activation(options: relationship[:options]) if dispatch[:relationship_type] == 'synapse_review' && delay.zero?
            dispatch
          end

          def tasker_relationships(trigger:, parent:, context:)
            find_subtasks(trigger_id: trigger[:function_id]).select do |relationship|
              case relationship[:relationship_type]
              when 'synapse_review'
                tasker_review_ready?(relationship: relationship, parent: parent, context: context)
              when 'technical_canary'
                tasker_canary_ready?(relationship: relationship, parent: parent, context: context)
              else
                relationship[:allow_new_chains] || (relationship[:chain_id] && relationship[:chain_id] == context[:chain_id])
              end
            end
          end

          def tasker_measured?(relationship:)
            %w[synapse_review technical_canary].include?(relationship[:relationship_type])
          end

          def tasker_canary_ready?(relationship:, parent:, context:)
            return false unless relationship[:allow_new_chains] && relationship[:status] == 'active'
            return false unless context[:required_parent_status] == task_status(name: :completed) && !context[:gaia_private]

            input = context.fetch(:result) { context[:results] }
            return false unless input.is_a?(Hash) && input[:success] == true && input[:events].is_a?(Array) && input[:events].one?

            tasker_parent_receipt?(parent: parent, trigger_id: relationship[:trigger_id], tenant_id: context[:tenant_id], expected: input)
          end

          # Filter before counting fanout. A review consumes exactly one
          # tracked receipt and never takes a slot from unrelated work.
          def tasker_review_ready?(relationship:, parent:, context:)
            return false unless relationship[:allow_new_chains] && relationship[:status] == 'active'
            return false unless parent[:tenant_id] == Legion::Settings.dig(:data, :tenant_id)
            return false unless context[:required_parent_status] == task_status(name: :completed) && !context[:gaia_private]
            return false unless tasker_parent_receipt?(parent: parent, trigger_id: relationship[:trigger_id], tenant_id: context[:tenant_id],
                                                       expected: { success: true, status: 'ready' })
            return false unless tasker_review_after_activation?(parent_id: parent[:id], options: relationship[:options])

            receipt = context.fetch(:result) { context[:results] }
            receipt.is_a?(Hash) && receipt[:success] == true && receipt[:status].to_s == 'ready' && !receipt[:error] && !receipt[:gaia_private]
          end

          def tasker_relationship_input(relationship:, parent:, result:, context:)
            return { payload: result, original_args: {} } if relationship[:relationship_type] == 'technical_canary'
            return { payload: result, original_args: context[:original_args] } unless relationship[:relationship_type] == 'synapse_review'

            { payload: { status: 'ready' }, original_args: {}, review_task: { parent_id: parent[:id], tenant_id: parent[:tenant_id] } }
          end

          def tasker_signal_admitted?(evaluation:, expected:)
            evaluation[:wrapped] == true && evaluation[:allowed] == true && !evaluation[:error] && evaluation[:success] != false &&
              evaluation[:signal_id].is_a?(Integer) && evaluation[:signal_id].positive? &&
              evaluation[:result] == expected
          end

          def tasker_evaluate_synapse(relationship:, evaluation_key:, input:, mismatch:)
            # Synapse is an optional extension. Unwrapped relationships use the ordinary stages.
            measured = tasker_measured?(relationship: relationship)
            if relationship[:relationship_type] == 'technical_canary'
              tasker_require_canary!
            elsif !tasker_synapse_available?
              return measured ? nil : { wrapped: false }
            end
            return if mismatch && measured

            # Synapse owns enrollment. It can decline a scoped delivery before
            # creating a signal, while unwrapped relationships keep their inputs.
            fields = mismatch ? { scope_mismatch: true, payload: {}, original_args: {} } : input
            evaluation = Legion::Extensions::Synapse::Integration.evaluate_relationship(
              relationship_id: relationship[:relationship_id], evaluation_key: evaluation_key, **fields
            )
            return if evaluation[:wrapped] && (mismatch || !evaluation[:allowed])
            return if measured && !tasker_signal_admitted?(evaluation: evaluation, expected: input[:payload])

            evaluation
          end

          def tasker_child_envelope(relationship:, parent:, trigger:, result:, depth:, context:)
            review = tasker_measured?(relationship: relationship)
            if review
              context = parent.slice(:tenant_id).compact.merge(context.slice(:deadline_at))
              relationship = relationship.except(:debug, :schema)
            end
            metadata = context.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS).except(:task_id, :message_id)
            metadata = metadata.except(:execution_token, :attempt_id) if context.key?(:required_parent_status)
            envelope = metadata.merge(relationship.slice(:relationship_id, :chain_id, :function_id, :function, :runner_class, :runner_id,
                                                         :runner_routing_key, :debug, :conditions, :transformation, :engine, :schema, :engine_options).compact)
            original = context[:original_args]
            envelope[:function_args] = original unless review
            envelope.merge!(args: result.is_a?(Hash) ? result : context.fetch(:args, original), results: result,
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

          def tasker_store_child(key:, values:, envelope:, context:, type:)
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
                next if values.key?(:tenant_id) && parent[:tenant_id] != values[:tenant_id]
                next if type && !tasker_measured_current?(type: type, parent: parent.values, task: values, options: envelope)
                next unless tasker_parent_ready?(parent: parent.values, trigger_id: envelope[:trigger_function_id], context: context)

                existing = tasker_existing_child(key: key)
                next { created: false, task: existing } if existing

                values[:idempotency_key] = model.idempotency_key_for(key)
              end

              tasker_reserve_child(values: values, type: type, envelope: envelope, delayed_signal: delayed_signal)
            end
          end

          def tasker_reserve_child(values:, type:, envelope:, delayed_signal:)
            reserved = type == 'technical_canary' || (type == 'synapse_review' && values[:task_delay].zero?)
            # A legacy worker can create an unkeyed child for the same
            # event while Synapse is evaluating the original receipt.
            return if reserved && Legion::Data::Model::Task.where(values.slice(:relationship_id, :parent_id)).any?

            # Old workers select every task.delayed row and rebuild the
            # publication without the saved arguments or task lineage.
            values[:status] = task_status(name: :dispatching) if reserved
            task = Legion::Data::Model::Task.create(values)
            tasker_attach_synapse(options: envelope, task_id: task.id) if delayed_signal || reserved
            { created: true, task: task.values }
          end

          def tasker_reuse_child(task:, mismatch:, type:)
            if mismatch
              saved = tasker_stored_payload(task: task)
              return if saved.is_a?(Hash) && saved[:options].is_a?(Hash) && saved[:options][:synapse_signal_id]
            end
            tasker_deliver_child(task: task, created: false, type: type)
          end

          def tasker_deliver_child(task:, created:, type:)
            reserved = %w[technical_canary synapse_review].include?(type) && task[:status] == task_status(name: :dispatching)
            return if reserved && type == 'synapse_review' && !reserved_review?(task: task)

            if (reserved || task[:status] == task_status(name: :delayed)) && task[:task_delay]&.zero?
              tasker_deliver(task: task, dispatch: tasker_dispatch_from_task(task: task), attached: created && reserved)
            end
            { created: created, task: task }
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

require 'legion/extensions/tasker'
require 'legion/extensions/tasker/helpers/delayed_dispatch'
require 'legion/extensions/tasker/helpers/review_route'
require 'legion/data'
require 'legion/transport'
require 'legion/transport/messages/dynamic'
require 'legion/transport/messages/subtask'
require 'legion/json/helper'
require 'legion/settings/helper'
require 'time'

module Legion
  module Extensions
    module Tasker
      module Helpers
        module TaskFinder
          class SynapseUnavailable < RuntimeError; end

          include Legion::Extensions::Tasker::Helpers::DelayedDispatch
          include Legion::Extensions::Tasker::Helpers::ReviewRoute
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::Transport::Task::Protocol::Helper
          include Legion::JSON::Helper

          def find_trigger(runner_class:, function:, **)
            row = tasker_models::Function
                  .join(:runners, id: :runner_id)
                  .where(Sequel[:functions][:name] => function.to_s, Sequel[:runners][:namespace] => runner_class.to_s)
                  .select(Sequel[:functions][:id].as(:function_id), Sequel[:functions][:runner_id], Sequel[:runners][:namespace])
                  .first
            row&.values&.dup
          end

          alias tasker_find_trigger find_trigger

          def find_subtasks(trigger_id:, **)
            tasker_models::Relationship
              .join(:functions, id: :action_id)
              .join(:runners, id: Sequel[:functions][:runner_id])
              .join(:extensions, id: Sequel[:runners][:extension_id])
              .where(Sequel[:relationships][:trigger_id] => trigger_id, Sequel[:relationships][:active] => true,
                     Sequel[:functions][:active] => true, Sequel[:functions][:remote_invocable] => true,
                     Sequel[:runners][:active] => true, Sequel[:extensions][:active] => true)
              .select_all(:relationships)
              .select_append(Sequel[:relationships][:id].as(:relationship_id),
                             Sequel[:runners][:id].as(:runner_id), Sequel[:runners][:queue], Sequel[:runners][:routing_key],
                             Sequel[:runners][:namespace],
                             Sequel[:runners][:namespace].as(:runner_class),
                             Sequel[:functions][:id].as(:function_id), Sequel[:functions][:name].as(:function),
                             Sequel[:extensions][:exchange])
              .order(Sequel[:relationships][:id]).all.map do |row|
                values = row.values.dup
                values[:runner_routing_key] = tasker_target_route(target: values, function: values[:function])
                values
              end
          end

          alias tasker_find_subtasks find_subtasks

          def find_delayed(**)
            tasker_models::Task
              .left_join(:functions, id: :function_id)
              .left_join(:runners, id: Sequel[:functions][:runner_id])
              .left_join(:extensions, id: Sequel[:runners][:extension_id])
              .left_join(:relationships, id: Sequel[:tasks][:relationship_id])
              .where(Sequel[:tasks][:status] => task_status(name: :delayed))
              .select_all(:tasks)
              .select_append(Sequel[:relationships][:delay].as(:relationship_delay), Sequel[:relationships][:chain_id],
                             Sequel[:functions][:name].as(:function_name), Sequel[:runners][:namespace].as(:runner_class),
                             Sequel[:runners][:id].as(:runner_id), Sequel[:runners][:queue], Sequel[:runners][:routing_key], Sequel[:extensions][:exchange])
              .order(Sequel[:tasks][:created], Sequel[:tasks][:id]).all.map do |row|
                values = row.values.dup
                values[:runner_routing_key] = tasker_target_route(target: values, function: values[:function_name]) if values[:function_name]
                values
              end
          end

          def tasker_find_delayed(**)
            tasker_models::Task.where(status: task_status(name: :delayed))
                               .order(:created, :id).to_enum(:each).lazy.map { |row| row.values.dup }
          end

          private

          def tasker_models
            @data_model || Legion::Data::Model
          end

          # The released schema has no lease columns. Older installations may
          # still have an execution token or an attempt ID on the parent row.
          def tasker_execution_matches?(task:, token:, attempt_id:, tenant_id:)
            return false if task.key?(:execution_token) && task[:execution_token] != token
            return false if task[:attempt_id] && task[:attempt_id].to_s != attempt_id.to_s

            !task[:tenant_id] || !tenant_id || task[:tenant_id] == tenant_id
          end

          def tasker_target_route(target:, function:)
            prefix = target[:routing_key]
            prefix = "#{target[:exchange]}.#{target[:queue]}" if prefix.to_s.strip.empty?
            "#{prefix}.#{function}"
          end

          def tasker_delay_seconds(delay:)
            value = delay.nil? ? settings.fetch(:default_delay_seconds) : Float(delay)
            raise ArgumentError, 'task delay must be finite and nonnegative' unless value.finite? && value >= 0

            value
          end

          def tasker_template_present?(template:, engine: nil)
            return !template.empty? if template.is_a?(Hash) || template.is_a?(Array)
            return false if template.nil?
            raise ArgumentError, 'task template must be a String, Hash or Array' unless template.is_a?(String)

            text = template.strip
            return false if text.empty?
            return true unless engine.to_s.strip.empty?

            !settings.fetch(:empty_templates).include?(text)
          end

          def tasker_stage(envelope:)
            types = Legion::Transport::Task::Protocol::MESSAGE_TYPES
            if tasker_template_present?(template: envelope[:conditions])
              { status: task_status(name: :conditioner_queued), routing_key: task_route(name: :conditioner), message_type: types.fetch(:subtask) }
            elsif tasker_template_present?(template: envelope[:transformation], engine: envelope[:engine])
              { status: task_status(name: :transformer_queued), routing_key: task_route(name: :transform), message_type: types.fetch(:transform) }
            else
              { status: task_status(name: :queued), routing_key: envelope.fetch(:runner_routing_key), message_type: types.fetch(:dynamic) }
            end
          end

          def tasker_blocked_status(task:, now: Time.now)
            return task_status(name: :cancelled) if task[:cancelled_at] || tasker_cancelled_statuses.include?(task[:status])
            return task_status(name: :expired) if tasker_expired_statuses.include?(task[:status])

            deadline = task[:deadline_at]
            deadline = Time.parse(deadline) if deadline.is_a?(String)
            task_status(name: :expired) if deadline && deadline <= now
          end

          def tasker_cancelled_statuses
            [task_status(name: :cancelled), 'cancelled', 'canceled']
          end

          def tasker_expired_statuses
            [task_status(name: :expired), 'expired', 'timeout', 'timed_out']
          end

          def tasker_parent_receipt?(parent:, trigger_id:, tenant_id:, expected:)
            return false unless parent[:id] && parent[:function_id] == trigger_id && parent[:tenant_id] == tenant_id
            return false unless parent[:status] == task_status(name: :completed) && !parent[:cancelled_at]
            return false unless parent[:results].is_a?(String) && !parent[:results].empty?

            json_load(parent[:results]) == expected
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :tasker_parent_receipt, task_id: parent[:id])
            false
          end

          def tasker_measured?(relationship:)
            %w[synapse_review technical_canary].include?(relationship[:relationship_type])
          end

          def tasker_synapse_current?(task:, dispatch:)
            options = dispatch.fetch(:options)
            type = dispatch[:relationship_type]
            measured = tasker_measured?(relationship: dispatch)
            return false unless review_type_matches?(type: type, dispatch: dispatch, task: task)
            return true unless measured || (task[:parent_id] && options[:synapse_signal_id])
            return false unless options[:parent_id] == task[:parent_id] && options[:tenant_id] == task[:tenant_id]
            return false unless options[:relationship_id] == task[:relationship_id]

            parent = Legion::Data::Model::Task[task[:parent_id]]
            return false unless parent && parent[:tenant_id] == task[:tenant_id]

            return true unless measured
            return false unless tasker_measured_current?(type: type, parent: parent.values, task: task, options: options)

            type != 'synapse_review' || review_dispatch_current?(task: task, dispatch: dispatch, options: options)
          end

          def tasker_measured_current?(type:, parent:, task:, options:)
            return false unless options[:results] == options[:args] && !options.key?(:function_args)
            return false unless options[:synapse_signal_id].is_a?(Integer) && options[:synapse_signal_id].positive?
            return tasker_canary_current?(parent: parent, task: task, options: options) if type == 'technical_canary'
            return false unless task[:master_id] == (parent[:master_id] || parent[:id]) && options[:master_id] == task[:master_id]
            return false unless options[:args] == { status: 'ready' }
            return false unless tasker_parent_receipt?(parent: parent, trigger_id: options[:trigger_function_id], tenant_id: task[:tenant_id],
                                                       expected: { success: true, status: 'ready' })

            tasker_review_active?(task: task, trigger_id: options[:trigger_function_id])
          end

          # Standalone clients have no host registry. On the host, a constant
          # can remain loaded even after a role change stopped its extension.
          def tasker_runner_available?(runner_class:)
            return true unless defined?(Legion::Extensions.dispatch_allowed_for_runner?)

            Legion::Extensions.dispatch_allowed_for_runner?(runner_class)
          end

          def tasker_synapse_available?
            return false unless defined?(Legion::Extensions::Synapse::Integration)
            return Legion::Extensions::Synapse::Integration.available? if defined?(Legion::Extensions::Synapse::Integration.available?)

            tasker_runner_available?(runner_class: 'Legion::Extensions::Synapse::Runners::Evaluate')
          end

          # A worker without Synapse 0.4.44 cannot consume the collector
          # receipt. Let the subscription retry it on a compatible worker.
          def tasker_require_canary!
            return if defined?(Legion::Extensions::Synapse::Helpers::TechnicalCanary) && tasker_synapse_available?

            raise SynapseUnavailable, 'Synapse technical evaluation unavailable'
          end

          def tasker_canary_current?(parent:, task:, options:)
            tasker_require_canary!
            return false unless tasker_parent_receipt?(parent: parent, trigger_id: options[:trigger_function_id],
                                                       tenant_id: task[:tenant_id], expected: options[:args])

            route = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.status(relationship_id: task[:relationship_id])
            route[:success] && route[:enrolled] && route[:source_function_id] == parent[:function_id] && route[:target_function_id] == task[:function_id]
          end

          def tasker_review_active?(task:, trigger_id:)
            row = Legion::Data::Model::Relationship.first(id: task[:relationship_id], trigger_id: trigger_id, action_id: task[:function_id],
                                                          relationship_type: 'synapse_review', allow_new_chains: true, status: 'active', active: true)
            row && tasker_review_after_activation?(parent_id: task[:parent_id], options: row[:options], pending: true)
          end

          def tasker_review_after_activation?(parent_id:, options:, pending: false)
            return true if options.nil?

            # Synapse owns the format. Retain pending work when a worker has
            # not loaded the optional extension that interprets the boundary.
            unless defined?(Legion::Extensions::Synapse::Helpers::RelationshipWrapper.review_cutoff) && tasker_synapse_available?
              raise SynapseUnavailable, 'Synapse review activation check unavailable' if pending

              log.debug { "action=review_handoff status=skipped reason=activation_unavailable parent_id=#{parent_id}" }
              return false
            end

            cutoff = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.review_cutoff(options: options)
            cutoff && parent_id > cutoff
          end

          def tasker_deliver(task:, dispatch:, attached: false)
            model = Legion::Data::Model::Task
            pending = task_status(name: :delayed)
            if task[:status] == task_status(name: :dispatching)
              return false unless dispatch[:relationship_type] == 'technical_canary' || reserved_review?(task: task)

              pending = task[:status]
            end
            unless tasker_synapse_current?(task: task, dispatch: dispatch)
              model.where(id: task[:id], status: pending).update(status: task_status(name: :blocked))
              log.warn("Tasker blocked stale Synapse delivery task_id=#{task[:id]} relationship_id=#{task[:relationship_id]}")
              return false
            end
            target = Legion::Data::Model::Function.where(id: task[:function_id], active: true, remote_invocable: true).first
            unless target && target.runner[:active] && target.runner.extension[:active]
              model.where(id: task[:id], status: pending).update(status: task_status(name: :blocked))
              log.warn("Tasker blocked unavailable destination task_id=#{task[:id]} function_id=#{task[:function_id]}")
              return false
            end
            raise ArgumentError, "task #{task[:id]} has conflicting target IDs" if dispatch[:options][:function_id] != target.id

            type = Legion::Transport::Task::Protocol::MESSAGE_TYPES.key(dispatch[:message_type])
            stage = { dynamic: :queued, subtask: :conditioner_queued, transform: :transformer_queued }.fetch(type)
            queued = task_status(name: stage)
            # A timer and a redelivered completion can both see the same pending task.
            selection = { id: task[:id], status: pending, cancelled_at: nil }
            selection.merge!(task.slice(:parent_id, :relationship_id, :tenant_id)) if dispatch[:options][:synapse_signal_id] && task[:parent_id]
            return false if model.where(selection).update(status: queued).zero?

            tasker_publish_claim(task: task, dispatch: dispatch, type: type, attached: attached, queued: queued, pending: pending)
          end

          def tasker_publish_claim(task:, dispatch:, type:, attached:, queued:, pending:)
            restore_pending = true
            begin
              tasker_publish(type: type, options: dispatch.fetch(:options), attached: attached) do
                # Interruption can occur after the broker has accepted the
                # packet but before the owner receives its confirmation.
                restore_pending = false if tasker_measured?(relationship: dispatch)
              end
              restore_pending = false
            rescue Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge, Legion::Transport::TenantQuota::QuotaExceededError => e
              restore_pending = true
              handle_exception(e, level: :warn, handled: false, operation: :tasker_prepare_publication, task_id: task[:id])
              raise
            rescue Legion::Transport::PublishRejected => e
              restore_pending = tasker_retryable_publication?(dispatch: dispatch, rejection: e)
              raise
            ensure
              Legion::Data::Model::Task.where(id: task[:id], status: queued).update(status: pending) if restore_pending
            end
            true
          end

          def tasker_retryable_publication?(dispatch:, rejection:)
            return true unless tasker_measured?(relationship: dispatch)

            # The evaluator or transport spool may already own this child.
            # Only a definite rejection permits another measured delivery.
            %i[unroutable nacked].include?(rejection.result[:status])
          end

          def tasker_publish(type:, options:, attached:)
            if type == :subtask && !tasker_template_present?(template: options[:transformation], engine: options[:engine])
              options = options.except(:transformation)
            end
            klass = type == :dynamic ? Legion::Transport::Messages::Dynamic : Legion::Transport::Messages::SubTask
            tasker_attach_synapse(options: options, task_id: options.fetch(:task_id)) unless attached
            message = klass.new(**options.except(:synapse_signal_id))
            yield if block_given?
            message.publish!
          end

          def tasker_attach_synapse(options:, task_id:)
            signal_id = options[:synapse_signal_id]
            return unless signal_id
            raise SynapseUnavailable, 'synapse integration unavailable for correlated dispatch' unless tasker_synapse_available?

            Legion::Extensions::Synapse::Integration.attach_task(
              signal_id: signal_id, task_id: task_id, runner_class: options.fetch(:runner_class), function: options.fetch(:function)
            )
          end
        end
      end
    end
  end
end

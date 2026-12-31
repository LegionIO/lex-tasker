# frozen_string_literal: true

require 'legion/extensions/tasker'
require 'legion/extensions/tasker/helpers/delayed_dispatch'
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
          class UnsupportedDispatch < ArgumentError
            attr_reader :task_id, :relationship_id, :reason

            def initialize(task:, reason: :unsupported_dispatch, **)
              @task_id = task[:id]
              @relationship_id = task[:relationship_id]
              @reason = reason
              super("Task #{task[:id]} has unsupported stored dispatch semantics")
            end

            def result(**)
              { success: false, status: 'task.blocked', reason: reason, task_id: task_id, relationship_id: relationship_id }
            end
          end

          include Legion::Extensions::Tasker::Helpers::DelayedDispatch
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::Transport::Task::Protocol::Helper
          include Legion::JSON::Helper

          def find_trigger(runner_class:, function:, **)
            trigger = tasker_models::Function.runner_function(runner_class: runner_class.to_s, function: function.to_s)
            log.debug { "action=find_trigger found=#{!trigger.nil?} function_id=#{trigger&.[](:function_id)}" }
            trigger
          end

          alias tasker_find_trigger find_trigger

          def find_subtasks(trigger_id:, **)
            relationships = tasker_models::Relationship.task_targets(trigger_id: trigger_id)
            log.debug { "action=find_subtasks trigger_id=#{trigger_id} count=#{relationships.length}" }
            relationships.map do |values|
              values.merge(runner_routing_key: tasker_target_route(target: values, function: values[:function]))
            end
          end

          alias tasker_find_subtasks find_subtasks

          def find_delayed(**)
            tasks = tasker_models::Task.delayed_with_targets
            log.debug { "action=find_delayed count=#{tasks.length}" }
            tasks.map do |values|
              next values unless values[:function_name]

              values.merge(runner_routing_key: tasker_target_route(target: values, function: values[:function_name]))
            end
          end

          def tasker_find_delayed(**)
            tasker_models::Task.where(status: task_status(name: :delayed))
                               .order(:created, :id).to_enum(:each).lazy.map { |row| row.values.dup }
          end

          def tasker_models
            @data_model || Legion::Data::Model
          end

          # The released schema has no lease columns. Older installations may
          # still have an execution token or an attempt ID on the parent row.
          def tasker_execution_matches?(task:, token:, attempt_id:, tenant_id:, **)
            return false if task.key?(:execution_token) && task[:execution_token] != token
            return false if task[:attempt_id] && task[:attempt_id].to_s != attempt_id.to_s

            !task[:tenant_id] || !tenant_id || task[:tenant_id] == tenant_id
          end

          def tasker_target_route(target:, function:, **)
            prefix = target[:routing_key]
            prefix = "#{target[:exchange]}.#{target[:queue]}" if prefix.to_s.strip.empty?
            "#{prefix}.#{function}"
          end

          def tasker_delay_seconds(delay:, **)
            value = delay.nil? ? settings.fetch(:default_delay_seconds) : Float(delay)
            raise ArgumentError, 'task delay must be finite and nonnegative' unless value.finite? && value >= 0

            value
          end

          def tasker_template_present?(template:, engine: nil, **)
            return !template.empty? if template.is_a?(Hash) || template.is_a?(Array)
            return false if template.nil?
            raise ArgumentError, 'task template must be a String, Hash or Array' unless template.is_a?(String)

            text = template.strip
            return false if text.empty?
            return true unless engine.to_s.strip.empty?

            !settings.fetch(:empty_templates).include?(text)
          end

          def tasker_stage(envelope:, **)
            types = Legion::Transport::Task::Protocol::MESSAGE_TYPES
            if tasker_template_present?(template: envelope[:conditions])
              { status: task_status(name: :conditioner_queued), routing_key: task_route(name: :conditioner), message_type: types.fetch(:subtask) }
            elsif tasker_template_present?(template: envelope[:transformation], engine: envelope[:engine])
              { status: task_status(name: :transformer_queued), routing_key: task_route(name: :transform), message_type: types.fetch(:transform) }
            else
              { status: task_status(name: :queued), routing_key: envelope.fetch(:runner_routing_key), message_type: types.fetch(:dynamic) }
            end
          end

          def tasker_blocked_status(task:, now: Time.now, **)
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

          def tasker_validate_dispatch!(task:, dispatch:, **)
            if dispatch[:relationship_type] && dispatch[:relationship_type] != 'chain'
              raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: task, reason: :unsupported_relationship_type)
            end
            return unless task[:relationship_id]

            relationship = Legion::Data::Model::Relationship[task[:relationship_id]]
            return if relationship && relationship[:relationship_type] == 'chain'

            raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: task, reason: :unsupported_relationship_type)
          end

          def tasker_deliver(task:, dispatch:, **)
            tasker_validate_dispatch!(task: task, dispatch: dispatch)
            model = Legion::Data::Model::Task
            pending = task_status(name: :delayed)
            unless task[:status] == pending
              log.debug { "action=deliver_task task_id=#{task[:id]} status=unchanged" }
              return false
            end

            target = Legion::Data::Model::Function.where(id: task[:function_id], active: true, remote_invocable: true).first
            unless target && target.runner[:active] && target.runner.extension[:active]
              model.where(id: task[:id], status: pending).update(status: task_status(name: :blocked))
              log.warn("Tasker blocked unavailable destination task_id=#{task[:id]} function_id=#{task[:function_id]}")
              return false
            end
            options = dispatch.fetch(:options)
            unless options[:function_id] == target.id && options[:function].to_s == target[:name] && options[:runner_class] == target.runner[:namespace]
              raise ArgumentError, "task #{task[:id]} has conflicting target registration"
            end

            type = Legion::Transport::Task::Protocol::MESSAGE_TYPES.key(dispatch[:message_type])
            stage = { dynamic: :queued, subtask: :conditioner_queued, transform: :transformer_queued }.fetch(type)
            queued = task_status(name: stage)
            selection = task.slice(:parent_id, :relationship_id, :tenant_id).merge(id: task[:id], status: pending, cancelled_at: nil)
            if model.where(selection).update(status: queued).zero?
              log.debug { "action=deliver_task task_id=#{task[:id]} status=claim_lost" }
              return false
            end

            tasker_publish_claim(task: task, dispatch: dispatch, type: type, queued: queued, pending: pending)
          end

          def tasker_publish_claim(task:, dispatch:, type:, queued:, pending:, **)
            restore_pending = true
            begin
              tasker_publish(type: type, options: dispatch.fetch(:options)) { restore_pending = false }
              restore_pending = false
            rescue Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge, Legion::Transport::TenantQuota::QuotaExceededError => e
              restore_pending = true
              handle_exception(e, level: :warn, handled: false, operation: :tasker_prepare_publication, task_id: task[:id])
              raise
            rescue Legion::Transport::PublishRejected => e
              restore_pending = tasker_retryable_publication?(rejection: e)
              handle_exception(e, level: :warn, handled: false, operation: :publish_child, task_id: task[:id], status: e.result[:status])
              raise
            ensure
              Legion::Data::Model::Task.where(id: task[:id], status: queued).update(status: pending) if restore_pending
            end
            log.debug { "action=publish_child task_id=#{task[:id]} status=accepted" }
            true
          end

          def tasker_retryable_publication?(rejection:, **)
            %i[unroutable nacked].include?(rejection.result[:status])
          end

          def tasker_publish(type:, options:, **)
            if type == :subtask && !tasker_template_present?(template: options[:transformation], engine: options[:engine])
              options = options.except(:transformation)
            end
            klass = type == :dynamic ? Legion::Transport::Messages::Dynamic : Legion::Transport::Messages::SubTask
            message = klass.new(**options)
            yield if block_given?
            message.publish!
          end
        end
      end
    end
  end
end

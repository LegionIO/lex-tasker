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

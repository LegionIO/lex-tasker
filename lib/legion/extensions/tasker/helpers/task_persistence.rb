# frozen_string_literal: true

module Legion
  module Extensions
    module Tasker
      module Helpers
        # The task-manager subscription invokes this persistence helper directly.
        # Keep it off the catalog of business functions built from runner methods.
        module TaskPersistence
          def generate_task_id(function_id:, status: task_status(name: :queued), **opts)
            values = opts.slice(:master_id, :parent_id, :relationship_id, :task_delay, :depth, :cancelled_at)
                         .merge(function_id: function_id, status: status)
            values[:task_delay] = tasker_delay_seconds(delay: opts.fetch(:task_delay, opts[:delay])).ceil if opts.key?(:delay) || opts.key?(:task_delay)
            values[:payload] = opts[:payload].is_a?(String) ? opts[:payload] : json_dump(opts[:payload]) if opts.key?(:payload)
            values[:function_args] = opts[:args].is_a?(String) ? opts[:args] : json_dump(opts[:args]) if opts.key?(:args)
            task = Legion::Data::Model::Task.create(values)
            log.info "action=persist_task task_id=#{task.id} function_id=#{function_id} status=#{status}"
            { **task.values, success: true, task_id: task.id }
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/continuation'

module Legion
  module Extensions
    module Tasker
      module Runners
        module CheckSubtask
          extend self

          include Legion::Extensions::Tasker::Helpers::Continuation

          def check_subtasks(runner_class:, function:, **opts)
            children = []
            trigger = find_trigger(runner_class: runner_class, function: function)
            return { success: true, subtasks: 0, created: 0 } unless trigger

            parent = tasker_parent(task_id: opts[:task_id])
            opts = tasker_parent_context(parent: parent, context: opts)
            blocked = tasker_parent_stop(task: parent) || tasker_parent_stop(task: opts)
            return { success: true, subtasks: 0, created: 0, status: blocked } if blocked
            unless tasker_parent_ready?(parent: parent, trigger_id: trigger[:function_id], context: opts)
              return { success: false, subtasks: 0, created: 0, reason: :parent_mismatch }
            end

            relationships = tasker_relationships(trigger: trigger, parent: parent, context: opts)
            unsupported = relationships.find { |relationship| relationship[:relationship_type] != 'chain' }
            if unsupported
              log.warn "action=check_subtasks status=blocked reason=unsupported_relationship_type relationship_id=#{unsupported[:relationship_id]}"
              return { success: false, subtasks: 0, created: 0, status: task_status(name: :blocked),
                       reason: :unsupported_relationship_type, relationship_id: unsupported[:relationship_id] }
            end
            results = opts.fetch(:result) { opts.fetch(:results, opts.fetch(:args, {})) }
            results = [results] unless results.is_a?(Array)
            opts[:original_args] ||= opts.fetch(:function_args, opts.fetch(:args, {}))
            depth = tasker_child_depth(parent: parent, context: opts, count: relationships.length * results.length)
            relationships.each do |relationship|
              results.each_with_index do |result, index|
                child = tasker_create_child(relationship: relationship, parent: parent, trigger: trigger,
                                            result: result, index: index, depth: depth, context: opts)
                children << child if child
              end
            end
            result = tasker_children_result(children: children)
            if children.empty?
              log.debug { "action=check_subtasks parent_id=#{parent[:id]} created=0 subtasks=0" }
            else
              log.info "action=check_subtasks parent_id=#{parent[:id]} created=#{result[:created]} subtasks=#{result[:subtasks]}"
            end
            result
          rescue Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch => e
            handle_exception(e, level: :warn, operation: :check_subtasks, task_id: e.task_id, relationship_id: e.relationship_id)
            tasker_children_result(children: children).merge(e.result)
          end
        end
      end
    end
  end
end

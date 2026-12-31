# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_finder'
require 'legion/json/parse_error'

module Legion
  module Extensions
    module Tasker
      module Data
        module DelayedDispatchMigration
          extend self

          include Legion::Settings::Helper
          include Legion::Extensions::Tasker::Helpers::TaskFinder

          # Verify historical payloads in place. Dispatch understands both formats.
          def upgrade(**)
            Legion::Data::Models.validate_shared_binding!(model: Legion::Data::Model::Task)
            log.debug { 'action=verify_delayed_dispatch status=starting' }
            checked = 0
            tasker_find_delayed.each do |task|
              payload = tasker_stored_payload(task: task)
              tasker_stored_delay(task: task, payload: payload)
              tasker_dispatch_from_task(task: task, payload: payload)
              checked += 1
            rescue Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch => e
              handle_exception(e, level: :warn, operation: :verify_delayed_dispatch, task_id: e.task_id, relationship_id: e.relationship_id)
              checked += 1
            rescue ArgumentError, KeyError, TypeError, Legion::JSON::ParseError => e
              handle_exception(e, level: :error, handled: false, operation: :verify_delayed_dispatch, task_id: task[:id])
              raise
            end
            log.info "action=verify_delayed_dispatch converted=0 verified=#{checked}"
            { converted: 0, verified: checked }
          end

          def rollback(**)
            Legion::Data::Model::Task.restore_delayed_dispatch_backups!
          end
        end
      end
    end
  end
end

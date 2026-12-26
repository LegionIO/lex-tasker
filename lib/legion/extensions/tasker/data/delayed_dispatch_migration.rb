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
          def upgrade(db:, **)
            raise ArgumentError, 'Tasker migration requires the active Data database' unless db.equal?(Legion::Data::Model::Task.db)

            checked = 0
            tasker_find_delayed.each do |task|
              payload = tasker_stored_payload(task: task)
              tasker_stored_delay(task: task, payload: payload)
              tasker_dispatch_from_task(task: task, payload: payload)
              checked += 1
            rescue ArgumentError, KeyError, TypeError, Legion::JSON::ParseError => e
              handle_exception(e, level: :error, handled: false, operation: :verify_delayed_dispatch, task_id: task[:id])
              raise
            end
            { converted: 0, verified: checked }
          end

          def rollback(db:, **)
            raise ArgumentError, 'Tasker rollback requires the active Data database' unless db.equal?(Legion::Data::Model::Task.db)

            require 'legion/extensions/tasker/data/delayed_dispatch_backup'
            backups = Legion::Data::Model::TaskerDelayedDispatchBackup
            db.transaction do
              rows = backups.all
              rows.each { |backup| tasker_restore_backup(backup: backup, db: db) }
              { restored: rows.length }
            end
          end

          private

          def tasker_restore_backup(backup:, db:)
            task_id = backup[:task_id]
            if db.table_exists?(:task_dispatches) && backup.class.where(Sequel[:tasker_delayed_dispatch_backups][:task_id] => task_id)
                                                           .join(:task_dispatches, task_id: :task_id).any?
              raise ArgumentError, "Cannot roll back dispatched task #{task_id}"
            end

            canonical = tasker_backup_values(values: backup[:canonical_values])
            original = tasker_backup_values(values: backup[:original_values])
            model = Legion::Data::Model::Task
            unexpected = (canonical.keys | original.keys) - model.columns
            raise ArgumentError, "Cannot roll back task #{task_id} without columns #{unexpected.join(', ')}" unless unexpected.empty?

            selected = model.where(id: task_id, status: task_status(name: :delayed)).where(canonical)
            raise ArgumentError, "Cannot roll back changed or missing task #{task_id}" unless selected.update(original) == 1

            backup.delete
          end

          def tasker_backup_values(values:)
            record = json_load(values)
            record.fetch(:payload)
            record[:deadline_at] = Time.parse(record[:deadline_at]).getlocal if record[:deadline_at].is_a?(String)
            record.slice(:payload, :depth, :task_delay, :deadline_at)
          end
        end
      end
    end
  end
end

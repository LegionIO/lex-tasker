# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_finder'
require 'legion/extensions/tasker/helpers/task_persistence'

module Legion
  module Extensions
    module Tasker
      module Runners
        module TaskManager
          extend self # -- Runner module methods need the included helpers.
          # The host includes a general task helper after loading this runner.
          # Keep the persistence contract for both module and instance callers.
          prepend Legion::Extensions::Tasker::Helpers::TaskPersistence

          include Legion::Extensions::Tasker::Helpers::TaskFinder

          def purge_old(age: nil, age_seconds: nil, limit: nil, status: task_status(name: :completed), now: Time.now, **)
            policy = settings.fetch(:housekeeping)
            age_seconds ||= Float(age) * 86_400 unless age.nil?
            age_seconds ||= policy.fetch(:purge_age_seconds)
            limit ||= policy.fetch(:purge_limit)
            if [nil, '*', ''].include?(status)
              status = Legion::Data::Model::Task::TERMINAL_STATUSES
            elsif !task_terminal_status?(status: status)
              raise ArgumentError, 'only terminal tasks may be purged'
            end
            raise ArgumentError, 'purge age must be positive' unless age_seconds.positive?

            aged = tasker_purge_candidates(status: status, cutoff: now - age_seconds)
            ids = aged.order(Sequel[:tasks][:created], Sequel[:tasks][:id]).limit(limit).select_map(Sequel[:tasks][:id])
            deleted = Legion::Data::Model::Task.where(id: ids, status: status).delete
            { success: true, deleted: deleted }
          end

          def expire_queued(age: nil, age_seconds: nil, limit: nil, now: Time.now, **)
            policy = settings.fetch(:housekeeping)
            age_seconds ||= Float(age) * 3600 unless age.nil?
            age_seconds ||= policy.fetch(:queued_age_seconds)
            raise ArgumentError, 'queue age must be positive' unless age_seconds.positive?

            limit ||= policy.fetch(:recovery_limit)
            statuses = policy.fetch(:queued_statuses).map { |name| task_status(name: name) }
            aged = Legion::Data::Model::Task.where(status: statuses).where { created <= now - age_seconds }
            tasks = aged.order(:created, :id).limit(limit).all
            counts = { success: true, expired: 0, cancelled: 0 }
            tasks.each do |task|
              status = tasker_blocked_status(task: task.values, now: now) || task_status(name: :expired)
              changed = Legion::Data::Model::Task.where(id: task.id, status: task[:status], cancelled_at: task[:cancelled_at]).update(status: status)
              counts[status == task_status(name: :cancelled) ? :cancelled : :expired] += changed
            end
            counts
          end

          private

          def tasker_purge_candidates(status:, cutoff:)
            model = Legion::Data::Model::Task
            aged = model.where(Sequel[:tasks][:status] => status).where(Sequel[:tasks][:created] <= cutoff)
            # Scheduler history can retain a foreign key even on a Tasker-only worker.
            %i[schedule_logs schedule_occurrences].each do |table|
              next unless model.db.table_exists?(table)

              aged = aged.left_join(table, task_id: Sequel[:tasks][:id]).where(Sequel[table][:task_id] => nil)
            end
            aged
          end
        end
      end
    end
  end
end

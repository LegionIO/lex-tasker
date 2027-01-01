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

          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :submit,
                       desc:       'Admit one original bound root and publish its saved native envelope once',
                       idempotent: true,
                       inputs:     { function_id: { type: :integer, required: true }, args: { type: :object, default: {} },
                                 context: { type: :object, default: {} }, idempotency_key: { type: :string, required: true } },
                       outputs:    { success: { type: :boolean }, created: { type: :boolean }, task_id: { type: :integer },
                                  task: { type: :object }, status: { type: :string }, published: { type: :boolean, nullable: true },
                                  publication_status: { type: :symbol }, reason: { type: :symbol } }

            definition :graph_revision,
                       desc:       'Read the complete persisted native graph commitment',
                       idempotent: true,
                       inputs:     { chain_id: { type: :integer, required: true }, tenant_id: { type: :string, required: true, nullable: true } },
                       outputs:    { success: { type: :boolean }, graph_revision: { type: :string }, reason: { type: :symbol } }

            definition :submission,
                       desc:       'Read the original task and retained publication evidence without sending',
                       idempotent: true,
                       inputs:     {
                         function_id: { type: :integer, required: true }, tenant_id: { type: :string, required: true, nullable: true },
                         idempotency_key: { type: :string, required: true }, args: { type: :object, required: true },
                         entry_binding: { type: :object, required: true }
                       },
                       outputs:    {
                         success: { type: :boolean }, found: { type: :boolean }, created: { type: :boolean },
                         task_id: { type: :integer }, task: { type: :object }, status: { type: :string },
                         published: { type: :boolean, nullable: true }, publication_status: { type: :symbol }, reason: { type: :symbol }
                       }
          end

          def graph_revision(chain_id:, tenant_id:, **)
            tasker_graph_snapshot(chain_id: chain_id, tenant_id: tenant_id).slice(:success, :graph_revision, :reason)
          end

          def submit(function_id:, idempotency_key:, args: {}, context: {}, **)
            { **tasker_submit(function_id: function_id, args: args, context: context, idempotency_key: idempotency_key) }
          end

          def submission(function_id:, tenant_id:, idempotency_key:, args:, entry_binding:, **)
            tasker_submission_input!(function_id: function_id, tenant_id: tenant_id, idempotency_key: idempotency_key,
                                     args: args, entry_binding: entry_binding)
            return { success: false, found: false, reason: :submission_unavailable } unless data_connected?

            key = tasker_models::Task.idempotency_key_for({ tasker: idempotency_key, function_id: function_id, tenant_id: tenant_id })
            matches = tasker_submission_rows(function_id: function_id, tenant_id: tenant_id, key: key)
            return { success: false, found: false, reason: :submission_unavailable } if matches.empty?
            return { success: false, found: false, reason: :submission_ambiguous } if matches.length > 1

            task = matches.first.values
            unless tasker_submission_matches?(task: task, args: args, entry_binding: entry_binding)
              return { success: false, found: false, reason: :idempotency_conflict }
            end

            tasker_submission_receipt(task: task).merge(found: true)
          end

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

            cutoff = now - age_seconds
            ids = Legion::Data::Model::Task.purge_candidates(cutoff: cutoff, limit: limit, statuses: status)
            deleted = Legion::Data::Model::Task.where(id: ids, status: status, created: ..cutoff).delete
            log.info "action=purge_tasks deleted=#{deleted}"
            { success: true, deleted: deleted }
          end

          def expire_queued(age: nil, age_seconds: nil, limit: nil, now: Time.now, **)
            policy = settings.fetch(:housekeeping)
            age_seconds ||= Float(age) * 3600 unless age.nil?
            age_seconds ||= policy.fetch(:queued_age_seconds)
            raise ArgumentError, 'queue age must be positive' unless age_seconds.positive?

            limit ||= policy.fetch(:recovery_limit)
            statuses = policy.fetch(:queued_statuses).map { |name| task_status(name: name) }
            aged = Legion::Data::Model::Task.where(status: statuses, created: ..(now - age_seconds))
            tasks = aged.order(:created, :id).limit(limit).all
            counts = { success: true, expired: 0, cancelled: 0 }
            tasks.each do |task|
              status = tasker_blocked_status(task: task.values, now: now) || task_status(name: :expired)
              changed = Legion::Data::Model::Task.where(id: task.id, status: task[:status], cancelled_at: task[:cancelled_at]).update(status: status)
              counts[status == task_status(name: :cancelled) ? :cancelled : :expired] += changed
            end
            if counts.values_at(:expired, :cancelled).sum.positive?
              log.info "action=expire_queued expired=#{counts[:expired]} cancelled=#{counts[:cancelled]}"
            else
              log.debug { 'action=expire_queued expired=0 cancelled=0' }
            end
            counts
          end
        end
      end
    end
  end
end

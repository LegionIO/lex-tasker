# frozen_string_literal: true

require 'legion/extensions/tasker/runners/check_subtask'
require 'legion/extensions/tasker/helpers/review_recovery'
require 'legion/settings/helper'

module Legion
  module Extensions
    module Tasker
      module Helpers
        # A worker from an older release can acknowledge a completion
        # without creating its child. The scheduled parent is the receipt.
        class TechnicalRecovery
          include Legion::Settings::Helper
          include Legion::Extensions::Tasker::Runners::CheckSubtask
          include Legion::Extensions::Tasker::Helpers::ReviewRecovery

          def poll(now: Time.now, clock: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC), **)
            poll_technical(now: now, clock: clock) || poll_reviews(now: now, clock: clock)
          end

          private

          def poll_technical(now:, clock:)
            return if @due && @due > clock

            # Recovery is optional on a Tasker-only host. Its absence must
            # never suppress the existing delayed queue wakeup.
            return unless defined?(Legion::Extensions::Synapse::Helpers::TechnicalCanary)
            return unless defined?(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence)

            @policy = settings.fetch(:technical_recovery)
            return unless @policy[:enabled] == true && Legion::Settings[:client][:shutting_down] != true
            return unless tasker_runner_available?(runner_class: 'Legion::Extensions::Scheduler::Runners::Schedule')
            return unless tasker_synapse_available?

            validate_policy!
            @due = clock + @policy[:interval_seconds]
            scan(now: now)
          end

          def validate_policy!
            %i[interval_seconds grace_seconds max_age_seconds batch_size].each do |key|
              value = @policy.fetch(key)
              raise ArgumentError, "technical_recovery.#{key} must be a positive integer" unless value.is_a?(Integer) && value.positive?
            end
            raise ArgumentError, 'technical recovery window must exceed grace' unless @policy[:max_age_seconds] > @policy[:grace_seconds]
          end

          def scan(now:)
            @tenant = Legion::Settings.dig(:data, :tenant_id)
            return unless @tenant.nil? || (@tenant.is_a?(String) && !@tenant.strip.empty?)
            return unless active_link?

            # Walk bounded pages so a malformed or duplicate event cannot
            # permanently displace newer eligible work.
            after = @cursor[:id] if @cursor && @cursor[:relationship] == @link[:id] && @cursor[:tenant] == @tenant
            rows = candidates(after: after, now: now)
            rows.each do |row|
              deferred = recover_row(row: row, now: now)
              return deferred if deferred
            end

            @cursor = { id: rows.last.id, tenant: @tenant, relationship: @link[:id] }.freeze if rows.size == @policy[:batch_size]
            @cursor = nil if rows.size < @policy[:batch_size]
            nil
          end

          def recover_row(row:, now:)
            return defer_shutdown(parent_id: row.id) if Legion::Settings[:client][:shutting_down] == true

            recovered = block_given? ? yield : recover(task: row.values, now: now)
            return if recovered

            defer_shutdown(parent_id: row.id) if Legion::Settings[:client][:shutting_down] == true
          rescue Legion::Extensions::Tasker::Helpers::TaskFinder::SynapseUnavailable => e
            raise unless Legion::Settings[:client][:shutting_down] == true

            # The reservation transaction has unwound. Leave the parent and
            # its keyed evaluation available to the next recovery pass.
            handle_exception(e, level: :warn, operation: :technical_recovery, parent_id: row.id, reason: :shutting_down)
            defer_shutdown(parent_id: row.id)
          end

          def defer_shutdown(parent_id:)
            log.info "Tasker technical recovery parent_id=#{parent_id} status=deferred reason=shutting_down"
            { success: false, status: :deferred, reason: :shutting_down, parent_id: parent_id }
          end

          def active_link?
            rows = Legion::Data::Model::Relationship.where(name: 'github.technical.eval', relationship_type: 'technical_canary',
                                                           active: true, status: 'active', allow_new_chains: true).limit(2).all
            return false unless rows.one?

            @link = rows.first.values
            verified = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.status(relationship_id: @link[:id])
            return false unless verified[:success] && verified[:enrolled]

            @trigger = find_trigger(runner_class: Legion::Extensions::Synapse::Helpers::TechnicalCanary::SOURCE, function: 'collect')
            return false unless @trigger && @trigger[:function_id] == @link[:trigger_id]

            @destination = find_subtasks(trigger_id: @link[:trigger_id]).find do |entry|
              entry[:relationship_id] == @link[:id] && entry[:relationship_type] == @link[:relationship_type] &&
                entry[:function_id] == @link[:action_id] && entry[:runner_class] == Legion::Extensions::Synapse::Helpers::TechnicalCanary::TARGET
            end
          end

          def candidates(after:, now:)
            parent = Sequel[:tasks]
            child = Sequel[:delivery]
            schedule = Sequel[:schedules]
            slot = Sequel[:schedule_occurrences]
            cutoff = now - @policy[:grace_seconds]
            since = now - @policy[:max_age_seconds]

            rows = Legion::Data::Model::Task
                   .join(:schedule_occurrences, task_id: parent[:id])
                   .join(:schedules, id: slot[:schedule_id])
                   .left_join(Sequel.as(:tasks, :delivery), parent_id: parent[:id], relationship_id: @link[:id])
                   .where(parent[:function_id] => @link[:trigger_id], parent[:status] => task_status(name: :completed),
                          parent[:tenant_id] => @tenant, parent[:cancelled_at] => nil, parent[:relationship_id] => nil, parent[:parent_id] => nil,
                          slot[:status] => task_status(name: :completed), slot[:completed_at] => since..cutoff,
                          schedule[:active] => true, schedule[:function_id] => @link[:trigger_id])
                   .where(parent[:created] >= since)
                   .exclude(parent[:results] => nil)
                   .where(retryable_child(child: child, window: since..cutoff))
                   .select_all(:tasks)
                   .select_append(*schedule_columns(schedule: schedule), slot[:id].as(:occurrence_id), child[:id].as(:delivery_id))
            rows = rows.where(parent[:id] > after) if after
            rows.order(parent[:id]).limit(@policy[:batch_size]).all
          end

          def schedule_columns(schedule:)
            [schedule[:id].as(:schedule_id), schedule[:name].as(:schedule_name), schedule[:context].as(:schedule_context),
             schedule[:payload].as(:schedule_payload), schedule[:definition_version].as(:version)]
          end

          def retryable_child(child:, window:)
            reserved = { child[:status] => task_status(name: :dispatching), child[:tenant_id] => @tenant,
                         child[:function_id] => @link[:action_id], child[:cancelled_at] => nil, child[:created] => window }
            Sequel.|({ child[:id] => nil }, reserved)
          end

          def original_reservation?(task:, result:)
            key = "task:#{task[:id]}:relationship:#{@link[:id]}:child:0"
            child = tasker_existing_child(key: key)
            return false unless child && child[:id] == task[:delivery_id] && child[:status] == task_status(name: :dispatching)
            return false unless child[:parent_id] == task[:id] && child[:master_id] == task[:id] && child[:task_delay]&.zero?
            return false unless decoded(value: child[:function_args], task_id: child[:id]) == result

            current_dispatch?(dispatch: decoded(value: child[:payload], task_id: child[:id]), result: result)
          end

          def current_dispatch?(dispatch:, result:)
            return false unless dispatch.is_a?(Hash) && dispatch[:relationship_type] == @link[:relationship_type]
            return false unless dispatch[:message_type] == Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic)

            options = dispatch[:options]
            options.is_a?(Hash) && options[:args] == result && options[:routing_key] == @destination[:runner_routing_key] &&
              options[:runner_class] == @destination[:runner_class] && options[:function] == @destination[:function]
          end

          def recover(task:, now:)
            # SQLite's default timestamp omits fractional seconds. Compare
            # actual times so a task created on the activation second counts.
            active_since = [@link[:created], @link[:updated]].compact.map(&:to_time).max
            return if task[:created].to_time < active_since

            result = decoded(value: task[:results], task_id: task[:id])
            return unless result.is_a?(Hash) && result[:repository].is_a?(String)
            return unless scheduled?(task: task, repository: result[:repository])
            return if tasker_blocked_status(task: task, now: now)
            return if task[:delivery_id] && !original_reservation?(task: task, result: result)

            context = { task_id: task[:id], result: result, required_parent_status: task_status(name: :completed), tenant_id: @tenant }
            return unless tasker_canary_ready?(relationship: @destination, parent: task, context: context)
            return unless tasker_parent_ready?(parent: task, trigger_id: @link[:trigger_id], context: context)

            depth = tasker_child_depth(parent: task, context: context, count: 1)
            child = tasker_create_child(relationship: @destination, parent: task, trigger: @trigger, result: result, index: 0, depth: depth, context: context)
            return unless child

            log.info "Tasker technical recovery parent_id=#{task[:id]} task_id=#{child[:task][:id]} created=#{child[:created]}"
            true
          end

          def scheduled?(task:, repository:)
            return false unless task[:schedule_name] == "#{@link[:name]}/#{repository}"

            args = { repository: repository }
            return false unless decoded(value: task[:schedule_payload], task_id: task[:id]) == args
            return false unless decoded(value: task[:function_args], task_id: task[:id]) == args
            return false unless decoded(value: task[:schedule_context], task_id: task[:id]) == { tenant_id: @tenant }.compact

            payload = decoded(value: task[:payload], task_id: task[:id])
            return false unless payload.is_a?(Hash) && payload[:args] == args && payload[:tenant_id] == @tenant
            return false unless payload[:function_id] == task[:function_id] && payload[:runner_class] == @trigger[:namespace] && payload[:function] == 'collect'

            payload.values_at(:schedule_id, :occurrence_id, :definition_version) == task.values_at(:schedule_id, :occurrence_id, :version)
          end

          def decoded(value:, task_id:)
            json_load(value) if value.is_a?(String)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :tasker_recovery_input, task_id: task_id)
            nil
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

require 'digest/sha2'

module Legion
  module Extensions
    module Tasker
      module Helpers
        # The existing delayed wake inspects only the enrolled review branch.
        module ReviewRecovery
          private

          def poll_reviews(now:, clock:)
            return if @review_due && @review_due > clock
            return unless defined?(Legion::Extensions::Synapse::Helpers::WorkflowReview)
            return unless defined?(Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_SOURCE)
            return if Legion::Settings[:client][:shutting_down] == true

            @policy = settings.fetch(:technical_recovery)
            return unless @policy[:enabled] == true

            validate_policy!
            @review_due = clock + @policy[:interval_seconds]
            @review = review_route
            unless @review
              log.debug { 'action=review_recovery status=skipped reason=no_eligible_route' }
              return
            end

            boundary = @review.values_at(:tenant, :relationship, :cutoff, :synapse)
            after = @review_cursor && @review_cursor[:boundary] == boundary ? @review_cursor[:id] : @review[:cutoff]
            rows = review_candidates(now: now, after: after)
            created = 0
            rows.each do |row|
              recovered = false
              deferred = recover_row(row: row, now: now) { recovered = recover_review(task: row.values, now: now) }
              return deferred if deferred

              created += 1 if recovered
            end
            @review_cursor = rows.size == @policy[:batch_size] ? { id: rows.last.id, boundary: boundary } : nil
            log.debug { "action=review_recovery status=checked examined=#{rows.size} created=#{created} skipped=#{rows.size - created}" }
            return if rows.empty?

            { success: true, review_recovery: { examined: rows.size, created: created, skipped: rows.size - created } }
          end

          def review_candidates(now:, after:)
            task = Sequel[:tasks]
            child = Sequel[:review_child]
            model = Legion::Data::Model::Task
            prior = model.from(Sequel.as(:tasks, :review_child))
                         .where(child[:parent_id] => task[:id])
                         .where(Sequel.|({ child[:relationship_id] => @review[:relationship] }, { child[:function_id] => @review[:destination][:function_id] }))
            since = now - @policy[:max_age_seconds]
            cutoff = now - @policy[:grace_seconds]
            fields = model.columns & %i[id created updated depth function_id master_id tenant_id cancelled_at status results execution_token attempt_id
                                        deadline_at]
            model.where(function_id: @review[:trigger][:function_id], status: task_status(name: :completed), tenant_id: @review[:tenant],
                        parent_id: nil, relationship_id: nil, cancelled_at: nil, created: since..cutoff)
                 .where(Sequel.function(:coalesce, task[:updated], task[:created]) <= cutoff)
                 .where(task[:id] > after).exclude(results: nil).exclude(prior.exists)
                 .select(*fields).order(:id).limit(@policy[:batch_size]).all
          end

          def recover_review(task:, now:)
            destination = @review[:destination]
            return if task[:master_id] && task[:master_id] != task[:id]
            return if task[:created].to_time < [destination[:created], destination[:updated]].compact.map(&:to_time).max
            return if tasker_blocked_status(task: task, now: now)

            result = { success: true, status: 'ready' }
            context = { task_id: task[:id], result: result, required_parent_status: task_status(name: :completed), tenant_id: @review[:tenant] }
            return unless tasker_review_ready?(relationship: destination, parent: task, context: context)
            return unless tasker_parent_ready?(parent: task, trigger_id: @review[:trigger][:function_id], context: context)
            return unless review_unclaimed?(parent_id: task[:id]) && review_route == @review

            depth = tasker_child_depth(parent: task, context: context, count: 1)
            child = tasker_create_child(relationship: destination, parent: task, trigger: @review[:trigger], result: result, index: 0, depth: depth,
                                        context: context)
            return unless child

            log.info "action=review_recovery status=created parent_id=#{task[:id]} task_id=#{child[:task][:id]}"
            true
          end

          def review_unclaimed?(parent_id:)
            key = "task:#{parent_id}:relationship:#{@review[:relationship]}:child:0"
            return false if tasker_existing_child(key: key)

            signal = Legion::Data::Model::Synapse::SynapseSignal.first(synapse_id: @review[:synapse], evaluation_key: key)
            !signal || reusable_review_signal?(signal: signal, parent_id: parent_id)
          end

          # Synapse stores the decision separately from the child. Preserve
          # ambiguous records for inspection without claiming or replacing them.
          def reusable_review_signal?(signal:, parent_id:)
            return false unless signal[:success_credit_pending] == true && signal[:passed_attention] == true && signal[:transform_success] == true
            return false if signal.values.values_at(:task_id, :target_function, :target_runner_class, :downstream_outcome).any?

            decision = decoded(value: signal[:evaluation_result], task_id: parent_id)
            return false unless decision.is_a?(Hash) && %w[observe filter transform autonomous].include?(decision[:mode])

            digest = Digest::SHA256.hexdigest(json_dump({ status: 'ready' }))
            decision == { mode: decision[:mode], passed: true, transformed: false, result_digest: digest }
          end

          # The normal child transaction already holds the parent lock. A
          # competing worker can create a child without an idempotency key.
          def tasker_reserve_child(values:, type:, envelope:, delayed_signal:)
            return super unless type == 'synapse_review'
            return if Legion::Settings[:client][:shutting_down] == true || review_route != @review
            return if Legion::Data::Model::Task.where(parent_id: values[:parent_id])
                                               .where(Sequel.|(values.slice(:function_id), values.slice(:relationship_id))).any?

            key = "task:#{values[:parent_id]}:relationship:#{@review[:relationship]}:child:0"
            signal = Legion::Data::Model::Synapse::SynapseSignal.where(id: envelope[:synapse_signal_id], synapse_id: @review[:synapse], evaluation_key: key,
                                                                       task_id: nil, downstream_outcome: nil, success_credit_pending: true,
                                                                       target_function: nil, target_runner_class: nil).for_update.first
            return unless signal && reusable_review_signal?(signal: signal, parent_id: values[:parent_id])

            dispatch = json_load(values[:payload])
            dispatch[:review_recovery] = @review.slice(:synapse, :relationship, :cutoff)
            values[:payload] = json_dump(dispatch)
            super(values: values, type: type, envelope: envelope, delayed_signal: true)
          end

          def tasker_deliver_child(task:, created:, type:)
            return super unless type == 'synapse_review'
            return unless created
            return if Legion::Settings[:client][:shutting_down] == true

            tasker_deliver(task: task, dispatch: tasker_dispatch_from_task(task: task), attached: true)
            { created: true, task: task }
          end
        end
      end
    end
  end
end

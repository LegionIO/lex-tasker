# frozen_string_literal: true

require 'digest/sha2'

module Legion
  module Extensions
    module Tasker
      module Helpers
        # A workflow review is bound to one activation and one registered
        # destination. Never infer an alternate route from a stale envelope.
        module ReviewRoute
          private

          def admitted_review_signal?(signal:, parent_id:)
            return false unless signal[:success_credit_pending] == true && signal[:passed_attention] == true && signal[:transform_success] == true
            return false unless signal[:evaluation_result].is_a?(String)

            decision = json_load(signal[:evaluation_result])
            return false unless decision.is_a?(Hash) && %w[observe filter transform autonomous].include?(decision[:mode])

            digest = Digest::SHA256.hexdigest(json_dump({ status: 'ready' }))
            decision == { mode: decision[:mode], passed: true, transformed: false, result_digest: digest }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :review_signal, parent_id: parent_id)
            false
          end

          def review_type_matches?(type:, dispatch:, task:)
            return true if type == 'synapse_review'
            return false if dispatch.key?(:review_recovery) || dispatch.key?(:review_cutoff)
            return true if type == 'technical_canary' || !task[:relationship_id]

            Legion::Data::Model::Relationship.where(id: task[:relationship_id], relationship_type: 'synapse_review').none?
          end

          def review_activation(options:)
            Legion::Extensions::Synapse::Helpers::RelationshipWrapper.review_cutoff(options: options) unless options.nil?
          end

          def reserved_review?(task:)
            return false unless task[:parent_id] && task[:relationship_id] && task[:task_delay]&.zero?

            key = "task:#{task[:parent_id]}:relationship:#{task[:relationship_id]}:child:0"
            return false unless task[:idempotency_key] == Legion::Data::Model::Task.idempotency_key_for(key)

            payload = tasker_stored_payload(task: task)
            payload.is_a?(Hash) && payload.key?(:review_cutoff) && payload[:options].is_a?(Hash) && payload.key?(:message_type)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :review_reservation, task_id: task[:id])
            false
          end

          def review_route(allow_legacy: false)
            return unless review_peer_available?

            wrapper = Legion::Extensions::Synapse::Helpers::RelationshipWrapper

            tenant = Legion::Settings.dig(:data, :tenant_id)
            return unless tenant.nil? || (tenant.is_a?(String) && !tenant.strip.empty?)

            review = Legion::Extensions::Synapse::Helpers::WorkflowReview.new
            return unless review.available?

            synapse = review.review_route_id
            return unless synapse

            link = active_review_link(wrapper: wrapper)
            return unless link && (allow_legacy || link[:options])

            return if link[:options] && !wrapper.respond_to?(:review_cutoff)

            cutoff = link[:options] ? review_activation(options: link[:options]) : 0
            return unless cutoff.is_a?(Integer) && cutoff >= 0

            review_registration(wrapper: wrapper, tenant: tenant, synapse: synapse, link: link, cutoff: cutoff)
          end

          def active_review_link(wrapper:)
            links = Legion::Data::Model::Relationship.where(name: wrapper::REVIEW_NAME).limit(2).all
            return unless links.one?

            link = links.first.values
            return unless link[:active] && link[:status] == 'active' && link[:relationship_type] == wrapper::REVIEW_TYPE

            return if Legion::Data::Model::Relationship.where(link.slice(:trigger_id, :action_id)).exclude(id: link[:id]).any?

            link
          end

          def review_registration(wrapper:, tenant:, synapse:, link:, cutoff:)
            return unless review_endpoint?(namespace: wrapper::REVIEW_SOURCE, function: 'advance', id: link[:trigger_id], tenant: tenant)
            return unless review_endpoint?(namespace: wrapper::REVIEW_TARGET, function: wrapper::REVIEW_FUNCTION, id: link[:action_id], tenant: tenant)

            trigger = find_trigger(runner_class: wrapper::REVIEW_SOURCE, function: 'advance')
            return unless trigger && trigger[:function_id] == link[:trigger_id]

            destination = find_subtasks(trigger_id: link[:trigger_id]).find do |entry|
              entry[:relationship_id] == link[:id] && entry[:function_id] == link[:action_id] && entry[:relationship_type] == wrapper::REVIEW_TYPE &&
                entry[:runner_class] == wrapper::REVIEW_TARGET && entry[:function] == wrapper::REVIEW_FUNCTION && entry[:options] == link[:options]
            end
            return unless destination && review_destination?(destination: destination)

            { tenant: tenant, synapse: synapse, cutoff: cutoff, relationship: link[:id], trigger: trigger, destination: destination }
          end

          def review_peer_available?
            return false unless defined?(Legion::Extensions::Synapse::Helpers::WorkflowReview)
            return false unless defined?(Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_SOURCE)
            return false unless tasker_synapse_available?

            wrapper = Legion::Extensions::Synapse::Helpers::RelationshipWrapper
            tasker_runner_available?(runner_class: wrapper::REVIEW_SOURCE) && tasker_runner_available?(runner_class: wrapper::REVIEW_TARGET)
          end

          def review_endpoint?(namespace:, function:, id:, tenant:)
            functions = Sequel[:functions]
            runners = Sequel[:runners]
            extensions = Sequel[:extensions]
            matches = Legion::Data::Model::Function.join(:runners, id: functions[:runner_id]).join(:extensions, id: runners[:extension_id])
                                                   .where(runners[:namespace] => namespace, functions[:name] => function)
                                                   .select(functions[:id], functions[:tenant_id], runners[:tenant_id].as(:runner_scope),
                                                           extensions[:tenant_id].as(:owner_scope), extensions[:namespace]).limit(2).all
            return false unless matches.one? && matches.first[:id] == id && matches.first[:namespace] == namespace.partition('::Runners::').first

            matches.first.values.values_at(:tenant_id, :runner_scope, :owner_scope).compact.all?(tenant)
          end

          # The installer accepts the catalog and the standard runner prefix.
          def review_destination?(destination:)
            prefix = case destination[:exchange]
                     when 'synapse' then 'synapse.gaia_report'
                     when 'lex.synapse' then 'lex.synapse.runners.gaia_report'
                     end
            prefix && destination[:runner_routing_key] == "#{prefix}.#{destination[:function]}"
          end

          def review_dispatch_current?(task:, dispatch:, options:)
            # Earlier optional integrations did not implement the GAIA runner.
            return true unless dispatch.key?(:review_recovery) || options[:function] == 'review_workflow' ||
                               defined?(Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_TARGET)

            raise Legion::Extensions::Tasker::Helpers::TaskFinder::SynapseUnavailable, 'review integration unavailable' unless review_peer_available?

            route = review_route(allow_legacy: !dispatch.key?(:review_recovery))
            return false unless route && review_lineage_matches?(task: task, dispatch: dispatch, route: route, options: options)
            return false unless review_target_matches?(task: task, options: options, destination: route[:destination])

            key = "task:#{task[:parent_id]}:relationship:#{task[:relationship_id]}:child:0"
            signal = Legion::Data::Model::Synapse::SynapseSignal.first(id: options[:synapse_signal_id], synapse_id: route[:synapse], evaluation_key: key,
                                                                       task_id: task[:id], downstream_outcome: nil, target_runner_class: options[:runner_class],
                                                                       target_function: options[:function])
            signal && admitted_review_signal?(signal: signal, parent_id: task[:parent_id])
          end

          def review_lineage_matches?(task:, dispatch:, route:, options:)
            return false unless dispatch[:message_type] == Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic)
            return false if dispatch.key?(:review_recovery) && task[:master_id] != task[:parent_id]
            return false if dispatch.key?(:review_recovery) && dispatch[:review_recovery] != route.slice(:synapse, :relationship, :cutoff)
            return false if dispatch.key?(:review_cutoff) && dispatch[:review_cutoff] != review_activation(options: route[:destination][:options])
            return false unless route[:tenant] == task[:tenant_id] && route[:relationship] == task[:relationship_id]

            route[:trigger][:function_id] == options[:trigger_function_id]
          end

          def review_target_matches?(task:, options:, destination:)
            return false unless destination[:function_id] == task[:function_id] && destination[:runner_routing_key] == options[:routing_key]
            return false unless options[:function_id] == task[:function_id] && options[:runner_id] == destination[:runner_id]
            return false unless options[:runner_routing_key] == destination[:runner_routing_key]
            return false unless destination.values_at(:runner_class, :function) == options.values_at(:runner_class, :function)

            task[:function_args].is_a?(String) && json_load(task[:function_args]) == { status: 'ready' }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :review_delivery, task_id: task[:id])
            false
          end
        end
      end
    end
  end
end

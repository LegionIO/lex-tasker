# frozen_string_literal: true

require 'legion/extensions/tasker'
require 'legion/extensions/tasker/helpers/delayed_dispatch'
require 'legion/extensions/tasker/helpers/bound_dispatch'
require 'legion/extensions/tasker/helpers/local_dispatch'
require 'legion/data'
require 'legion/data/helper'
require 'legion/transport'
require 'legion/transport/helper'
require 'legion/transport/messages/dynamic'
require 'legion/transport/messages/subtask'
require 'legion/json/helper'
require 'legion/settings/helper'
require 'time'

module Legion
  module Extensions
    module Tasker
      module Helpers
        module TaskFinder
          class UnsupportedDispatch < ArgumentError
            attr_reader :task_id, :relationship_id, :reason

            def initialize(task:, reason: :unsupported_dispatch, **)
              @task_id = task[:id]
              @relationship_id = task[:relationship_id]
              @reason = reason
              super("Task #{task[:id]} has unsupported stored dispatch semantics")
            end

            def result(**)
              { success: false, status: 'task.blocked', reason: reason, task_id: task_id, relationship_id: relationship_id }
            end
          end

          include Legion::Extensions::Tasker::Helpers::DelayedDispatch
          include Legion::Extensions::Tasker::Helpers::BoundDispatch
          include Legion::Extensions::Tasker::Helpers::LocalDispatch
          include Legion::Settings::Helper
          include Legion::Data::Helper
          include Legion::Transport::Helper
          include Legion::Logging::Helper
          include Legion::Transport::Task::Protocol::Helper
          include Legion::JSON::Helper

          def find_trigger(runner_class:, function:, **)
            trigger = tasker_models::Function.runner_function(runner_class: runner_class.to_s, function: function.to_s)
            log.debug { "action=find_trigger found=#{!trigger.nil?} function_id=#{trigger&.[](:function_id)}" }
            trigger
          end

          alias tasker_find_trigger find_trigger

          def find_subtasks(trigger_id:, chain_id: nil, tenant_id: nil, **)
            if chain_id
              snapshot = tasker_graph_snapshot(chain_id: chain_id, tenant_id: tenant_id)
              return [] unless snapshot[:success]

              return tasker_graph_targets(graph: snapshot[:graph], trigger_id: trigger_id, tenant_id: tenant_id)
            end

            relationships = tasker_models::Relationship.task_targets(trigger_id: trigger_id)
            relationships = relationships.select { |row| row[:status] == 'active' && !tasker_local_edge?(edge: row) }
            log.debug { "action=find_subtasks trigger_id=#{trigger_id} count=#{relationships.length}" }
            relationships.map do |values|
              values.merge(runner_routing_key: tasker_target_route(target: values, function: values[:function]))
            end
          end

          alias tasker_find_subtasks find_subtasks

          def find_delayed(**)
            tasks = tasker_models::Task.delayed_with_targets
            log.debug { "action=find_delayed count=#{tasks.length}" }
            tasks.map do |values|
              next values unless values[:function_name]

              values.merge(runner_routing_key: tasker_target_route(target: values, function: values[:function_name]))
            end
          end

          def tasker_find_delayed(**)
            tasker_models::Task.where(status: task_status(name: :delayed))
                               .order(:created, :id).to_enum(:each).lazy.map { |row| row.values.dup }
          end

          def tasker_models
            @data_model || Legion::Data::Model
          end

          # The released schema has no lease columns. Older installations may
          # still have an execution token or an attempt ID on the parent row.
          def tasker_execution_matches?(task:, token:, attempt_id:, tenant_id:, **)
            payload = tasker_stored_payload(task: task)
            if tasker_canonical_payload?(payload: payload) && payload.key?(:execution)
              execution = payload[:execution]
              return false unless tasker_claim_record_valid?(execution: execution)

              return execution[:execution_token] == token && execution[:attempt_id] == attempt_id && task[:tenant_id] == tenant_id
            end
            return false if task.key?(:execution_token) && task[:execution_token] != token
            return false if task[:attempt_id] && task[:attempt_id].to_s != attempt_id.to_s

            !task[:tenant_id] || !tenant_id || task[:tenant_id] == tenant_id
          end

          def tasker_target_route(target:, function:, **)
            prefix = target[:routing_key]
            prefix = "#{target[:exchange]}.#{target[:queue]}" if prefix.to_s.strip.empty?
            "#{prefix}.#{function}"
          end

          def tasker_delay_seconds(delay:, **)
            value = delay.nil? ? settings.fetch(:default_delay_seconds) : Float(delay)
            raise ArgumentError, 'task delay must be finite and nonnegative' unless value.finite? && value >= 0

            value
          end

          def tasker_template_present?(template:, engine: nil, **)
            return !template.empty? if template.is_a?(Hash) || template.is_a?(Array)
            return false if template.nil?
            raise ArgumentError, 'task template must be a String, Hash or Array' unless template.is_a?(String)

            text = template.strip
            return false if text.empty?
            return true unless engine.to_s.strip.empty?

            !settings.fetch(:empty_templates).include?(text)
          end

          def tasker_stage(envelope:, **)
            types = Legion::Transport::Task::Protocol::MESSAGE_TYPES
            if tasker_template_present?(template: envelope[:conditions])
              { status: task_status(name: :conditioner_queued), routing_key: task_route(name: :conditioner), message_type: types.fetch(:subtask) }
            elsif tasker_template_present?(template: envelope[:transformation], engine: envelope[:engine])
              { status: task_status(name: :transformer_queued), routing_key: task_route(name: :transform), message_type: types.fetch(:transform) }
            else
              { status: task_status(name: :queued), routing_key: envelope.fetch(:runner_routing_key), message_type: types.fetch(:dynamic) }
            end
          end

          def tasker_blocked_status(task:, now: Time.now, **)
            return task_status(name: :cancelled) if task[:cancelled_at] || tasker_cancelled_statuses.include?(task[:status])
            return task_status(name: :expired) if tasker_expired_statuses.include?(task[:status])

            deadline = task[:deadline_at]
            deadline = Time.parse(deadline) if deadline.is_a?(String)
            task_status(name: :expired) if deadline && deadline <= now
          end

          def tasker_cancelled_statuses
            [task_status(name: :cancelled), 'cancelled', 'canceled']
          end

          def tasker_expired_statuses
            [task_status(name: :expired), 'expired', 'timeout', 'timed_out']
          end

          def tasker_validate_dispatch!(task:, dispatch:, **)
            if dispatch[:relationship_type] && dispatch[:relationship_type] != 'chain'
              raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: task, reason: :unsupported_relationship_type)
            end
            return unless task[:relationship_id]

            relationship = Legion::Data::Model::Relationship[task[:relationship_id]]
            if relationship && relationship[:relationship_type] == 'chain'
              valid = relationship[:active] && relationship[:status] == 'active' && relationship[:action_id] == task[:function_id]
              valid &&= tasker_location_matches?(task: task, edge: relationship.values, dispatch: dispatch)
              if relationship[:chain_id]
                chain_id = relationship[:chain_id]
                valid &&= dispatch.dig(:entry_binding, :chain_id) == chain_id && dispatch[:options][:chain_id] == chain_id &&
                          tasker_graph_chain(chain_id: chain_id)
              end
              tasker_bound_refusal!(task: task, reason: :chain_binding_mismatch) unless valid
              return
            end

            raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: task, reason: :unsupported_relationship_type)
          end

          def tasker_deliver(task:, dispatch:, graph_revision: nil, **)
            return false unless task[:status] == task_status(name: :delayed)

            saved = tasker_dispatch_from_task(task: task)
            tasker_bound_refusal!(task: task, reason: :chain_binding_mismatch) unless saved == dispatch
            tasker_validate_dispatch!(task: task, dispatch: saved)
            tasker_deliver_saved(task: task, dispatch: saved, graph_revision: graph_revision)
          end

          def tasker_publish_claim(task:, dispatch:, type:, queued:, pending:, **)
            restore_pending = true
            begin
              tasker_publish(type: type, options: dispatch.fetch(:options)) { restore_pending = false }
              restore_pending = false
            rescue Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge, Legion::Transport::TenantQuota::QuotaExceededError => e
              restore_pending = true
              handle_exception(e, level: :warn, handled: false, operation: :tasker_prepare_publication, task_id: task[:id])
              raise
            rescue Legion::Transport::PublishRejected => e
              restore_pending = tasker_retryable_publication?(rejection: e)
              handle_exception(e, level: :warn, handled: false, operation: :publish_child, task_id: task[:id], status: e.result[:status])
              raise
            ensure
              Legion::Data::Model::Task.where(id: task[:id], status: queued).update(status: pending) if restore_pending
            end
            log.debug { "action=publish_child task_id=#{task[:id]} status=accepted" }
            true
          end

          def tasker_retryable_publication?(rejection:, **)
            %i[unroutable nacked].include?(rejection.result[:status])
          end

          def tasker_publish(type:, options:, message: nil, publication: {}, **)
            message ||= tasker_message(type: type, options: options)
            yield if block_given?
            message.publish!(**publication)
          end

          def tasker_message(type:, options:, **)
            if type == :subtask && !tasker_template_present?(template: options[:transformation], engine: options[:engine])
              options = options.except(:transformation)
            end
            klass = type == :dynamic ? Legion::Transport::Messages::Dynamic : Legion::Transport::Messages::SubTask
            klass.new(**options)
          end

          def next_assignment(task_id:, function_id:, relationship_id: nil, **)
            tasker_assignment_input!(task_id: task_id, function_id: function_id, relationship_id: relationship_id)
            unavailable = { success: false, reason: :next_assignment_unavailable }
            return unavailable unless data_connected?

            task = tasker_models::Task[task_id]&.values
            return unavailable unless task && tasker_assignment_source_eligible?(task: task)

            binding = tasker_bound_binding(task: task)
            return unavailable unless binding

            snapshot = tasker_check_graph!(task: task, binding: binding)
            candidates = tasker_assignment_candidates(task: task, function_id: function_id, relationship_id: relationship_id, graph: snapshot[:graph])
            return { success: false, reason: :next_assignment_ambiguous } if candidates.length > 1
            return unavailable if candidates.empty?

            { success: true, task_id: task_id, tenant_id: task[:tenant_id], chain_id: binding[:chain_id],
              graph_revision: binding[:graph_revision], entry_binding: binding, relationship: candidates.first }
          rescue Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch => e
            handle_exception(e, level: :warn, operation: :next_assignment, task_id: task_id)
            { success: false, reason: e.reason }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :next_assignment, task_id: task_id)
            { success: false, reason: :next_assignment_unavailable }
          end

          private

          def tasker_deliver_saved(task:, dispatch:, graph_revision: nil, **)
            model = Legion::Data::Model::Task
            pending = task_status(name: :delayed)
            type = Legion::Transport::Task::Protocol::MESSAGE_TYPES.key(dispatch[:message_type])
            stage = if dispatch[:message_type] == 'local'
                      :queued
                    else
                      { dynamic: :queued, subtask: :conditioner_queued, transform: :transformer_queued }.fetch(type)
                    end
            queued = task_status(name: stage)
            if dispatch.key?(:entry_binding)
              outcome = tasker_publish_bound(task: task, dispatch: dispatch, pending: pending, queued: queued,
                                             expected_revision: graph_revision)
              return outcome[:sent] == true
            end

            registration = tasker_registration(function_id: task[:function_id], tenant_id: dispatch[:options][:tenant_id])
            unless registration
              model.where(id: task[:id], status: pending).update(status: task_status(name: :blocked))
              log.warn("Tasker blocked unavailable destination task_id=#{task[:id]} function_id=#{task[:function_id]}")
              return false
            end
            options = dispatch.fetch(:options)
            unless tasker_target_matches?(options: options, registration: registration)
              raise ArgumentError, "task #{task[:id]} has conflicting target registration"
            end

            selection = task.slice(:parent_id, :master_id, :relationship_id, :tenant_id, :function_id, :payload, :function_args, :task_delay)
                            .merge(id: task[:id], status: pending, cancelled_at: nil)
            if model.where(selection).update(status: queued).zero?
              log.debug { "action=deliver_task task_id=#{task[:id]} status=claim_lost" }
              return false
            end

            tasker_publish_claim(task: task, dispatch: dispatch, type: type, queued: queued, pending: pending)
          end

          def tasker_parent_arguments(parent:, **)
            return json_load(parent[:function_args]) if parent[:function_args].is_a?(String)

            payload = tasker_stored_payload(task: parent)
            payload[:options][:args] if tasker_canonical_payload?(payload: payload)
          end

          def tasker_rule_options(edge:, parent:, **)
            rules = edge[:options].is_a?(String) && !edge[:options].strip.empty? ? json_load(edge[:options]) : {}
            tasker_bound_refusal!(task: parent, reason: :graph_revision_unavailable) unless rules.is_a?(Hash)

            rules.slice(:schema, :engine_options)
          end

          def tasker_target_matches?(options:, registration:, **)
            function, runner, extension = registration.values_at(:function, :runner, :extension)
            return false unless options[:function_id] == function[:id] && options[:function] == function[:name]
            return false unless options[:runner_class] == runner[:namespace] && (!options[:runner_id] || options[:runner_id] == runner[:id])

            route = tasker_target_route(target: runner.values.merge(exchange: extension[:exchange]), function: function[:name])
            (options[:runner_routing_key] || options[:routing_key]) == route
          end

          # Bound writes require the published Data 1.11.29 protocol.
          def tasker_bound_writes_available?(**)
            Gem::Version.new(Legion::Data::VERSION) >= Gem::Version.new(Legion::Extensions::Tasker::BOUND_DATA_MINIMUM)
          end

          def tasker_submission_rows(function_id:, tenant_id:, key:, **)
            matches = tasker_models::Task.where(idempotency_key: key)
            matches = matches.or(bound_submission_key: key) if tasker_models::Task.columns.include?(:bound_submission_key)
            matches.where(function_id: function_id, tenant_id: tenant_id).limit(2).all
          end

          def tasker_registration(function_id:, tenant_id:, **)
            function = tasker_models::Function[function_id]
            runner = function&.runner
            extension = runner&.extension
            return unless tasker_target_eligible?(function: function, runner: runner, extension: extension, tenant_id: tenant_id)

            { function: function, runner: runner, extension: extension }
          end

          def tasker_target_revision(registration:, **)
            rows = registration.transform_values { |row| row.is_a?(Hash) ? row : tasker_graph_row(row: row) }
            tasker_models::Task.idempotency_key_for(rows)
          end

          def tasker_active_trigger?(graph:, function_id:, **)
            graph[:relationships].any? do |edge|
              edge[:trigger_id] == function_id && edge[:active] && edge[:status] == 'active' && edge[:relationship_type] == 'chain'
            end
          end

          def tasker_guard_graph(snapshot:, root_function_id:, tenant_id:, parent: nil, local_root: false, **)
            if parent || local_root
              # A local source must already belong to the graph guarded by Data.
              graph = snapshot.fetch(:graph)
              source = tasker_graph_endpoint(graph: graph, function_id: root_function_id)
              return unless tasker_endpoint_active?(tenant_id: tenant_id, **source)

              return if local_root && !tasker_active_trigger?(graph: graph, function_id: root_function_id)

              return graph.merge(root_function_id: root_function_id)
            end

            root = tasker_registration(function_id: root_function_id, tenant_id: tenant_id)
            return unless root

            graph = snapshot.fetch(:graph).transform_values { |value| value.is_a?(Array) ? value.dup : value }
            { functions: :function, runners: :runner, extensions: :extension }.each do |collection, kind|
              values = tasker_graph_row(row: root.fetch(kind))
              graph[collection] << values unless graph[collection].any? { |row| row[:id] == values[:id] }
              graph[collection] = graph[collection].sort_by { |row| row[:id] }
            end
            graph.merge(root_function_id: root_function_id)
          end

          def tasker_graph_registration(graph:, function_id:, tenant_id:, edge: nil, local_root: false, **)
            endpoint = tasker_graph_endpoint(graph: graph, function_id: function_id)
            if local_root || (edge && tasker_local_edge?(edge: edge))
              return endpoint if tasker_endpoint_active?(tenant_id: tenant_id, **endpoint)

              return
            end

            endpoint if tasker_target_eligible?(tenant_id: tenant_id, **endpoint)
          end

          def tasker_graph_endpoint(graph:, function_id:, **)
            function = graph[:functions].find { |row| row[:id] == function_id }
            runner = graph[:runners].find { |row| function && row[:id] == function[:runner_id] }
            extension = graph[:extensions].find { |row| runner && row[:id] == runner[:extension_id] }
            { function: function, runner: runner, extension: extension }
          end

          def tasker_guard_task(task:, **)
            task.slice(*tasker_models::Task::BOUND_TASK_FIELDS, :execution_token, :attempt_id)
          end

          def tasker_compare_task(task:, values:, **)
            if Gem::Version.new(Legion::Data::VERSION) < Gem::Version.new(Legion::Extensions::Tasker::MATCHING_DATA_MINIMUM)
              return { success: false, changed: false, task_id: task[:id], reason: :unavailable }
            end

            tasker_models::Task.update_matching(expected_task: tasker_guard_task(task: task), values: values)
          end

          def tasker_assignment_input!(task_id:, function_id:, relationship_id:, **)
            raise ArgumentError, 'task_id must be a positive Integer' unless task_id.is_a?(Integer) && task_id.positive?
            raise ArgumentError, 'function_id must be a positive Integer' unless function_id.is_a?(Integer) && function_id.positive?
            return if relationship_id.nil? || (relationship_id.is_a?(Integer) && relationship_id.positive?)

            raise ArgumentError, 'relationship_id must be a positive Integer or nil'
          end

          def tasker_assignment_source_eligible?(task:, **)
            return false if tasker_blocked_status(task: task)
            return false if task_terminal_status?(status: task[:status]) && task[:status] != task_status(name: :completed)

            payload = tasker_stored_payload(task: task)
            !tasker_canonical_payload?(payload: payload) || tasker_blocked_status(task: payload[:options]).nil?
          end

          def tasker_assignment_candidates(task:, function_id:, relationship_id:, graph:, **)
            graph[:relationships].filter_map do |edge|
              next unless edge[:active] && edge[:status] == 'active' && edge[:trigger_id] == task[:function_id] && edge[:action_id] == function_id
              next unless edge[:relationship_type] == 'chain'
              next if relationship_id && edge[:id] != relationship_id

              tasker_assignment_target(edge: edge, graph: graph, tenant_id: task[:tenant_id])
            end
          end

          def tasker_graph_targets(graph:, trigger_id:, tenant_id:, **)
            graph[:relationships].filter_map do |edge|
              next unless edge[:active] && edge[:status] == 'active' && edge[:trigger_id] == trigger_id

              tasker_assignment_target(edge: edge, graph: graph, tenant_id: tenant_id)
            end
          end

          def tasker_assignment_target(edge:, graph:, tenant_id:, **)
            endpoint = tasker_graph_registration(graph: graph, function_id: edge[:action_id], tenant_id: tenant_id, edge: edge)
            return unless endpoint

            function, runner, extension = endpoint.values_at(:function, :runner, :extension)
            target = edge.merge(relationship_id: edge[:id], function_id: function[:id], function: function[:name], runner_class: runner[:namespace],
                                runner_id: runner[:id], namespace: runner[:namespace])
            return target if tasker_local_edge?(edge: edge)

            route = tasker_target_route(target: runner.merge(exchange: extension[:exchange]), function: function[:name])
            target.merge(runner_routing_key: route, exchange: extension[:exchange], queue: runner[:queue], routing_key: runner[:routing_key])
          end

          def tasker_target_eligible?(function:, runner:, extension:, tenant_id:, **)
            return false unless tasker_endpoint_active?(function: function, runner: runner, extension: extension, tenant_id: tenant_id)

            function[:remote_invocable] && extension[:exchange].is_a?(String) && !extension[:exchange].strip.empty?
          end

          def tasker_endpoint_active?(function:, runner:, extension:, tenant_id:, **)
            return false unless function && runner && extension
            return false unless function[:active] && runner[:active] && extension[:active]
            return false unless [function[:name], runner[:namespace]].all? { |value| value.is_a?(String) && !value.strip.empty? }

            [function, runner, extension].all? { |row| row[:tenant_id].nil? || row[:tenant_id] == tenant_id }
          end

          def tasker_graph_snapshot(chain_id:, tenant_id:, **)
            unavailable = { success: false, reason: :graph_revision_unavailable }
            return unavailable unless data_connected? && chain_id.is_a?(Integer) && chain_id.positive?
            return unavailable unless tenant_id.nil? || tenant_id.is_a?(String)

            chain = tasker_graph_chain(chain_id: chain_id)
            return unavailable unless chain

            graph = tasker_graph_members(chain: chain)
            return unavailable unless graph && tasker_graph_value_valid?(value: graph) && tasker_graph_json_valid?(graph: graph)

            { success: true, graph_revision: tasker_models::Task.idempotency_key_for({ tenant_id: tenant_id, graph: graph }), graph: graph }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :tasker_graph_revision, chain_id: chain_id)
            { success: false, reason: :graph_revision_unavailable }
          end

          def tasker_graph_chain(chain_id:, **)
            models = tasker_models
            owners = [models::Chain, models::Relationship, models::Function, models::Runner, models::Extension]
            return unless owners.all? { |owner| owner.db.equal?(models::Task.db) }

            chain = models::Chain.where(id: chain_id, active: true).first
            return unless chain
            return unless models::Chain.where(name: chain[:name], active: true).limit(2).select_map(:id) == [chain_id]

            chain
          end

          def tasker_graph_members(chain:, **)
            models = tasker_models
            relationships = models::Relationship.where(chain_id: chain.id).order(:id).all.map { |row| tasker_graph_row(row: row) }
            function_ids = relationships.flat_map { |row| row.values_at(:trigger_id, :action_id) }.uniq
            return if function_ids.any?(&:nil?)

            functions = tasker_graph_rows(model: models::Function, ids: function_ids)
            return unless functions.length == function_ids.length

            runner_ids = functions.map { |row| row.fetch(:runner_id) }.uniq
            runners = tasker_graph_rows(model: models::Runner, ids: runner_ids)
            return unless runners.length == runner_ids.length

            extension_ids = runners.map { |row| row.fetch(:extension_id) }.uniq
            extensions = tasker_graph_rows(model: models::Extension, ids: extension_ids)
            return unless extensions.length == extension_ids.length

            { chain: tasker_graph_row(row: chain), relationships: relationships,
              functions: functions, runners: runners, extensions: extensions }
          end

          def tasker_graph_rows(model:, ids:, **)
            return [] if ids.empty?

            model.where(id: ids).order(:id).all.map { |row| tasker_graph_row(row: row) }
          end

          def tasker_graph_row(row:, **)
            values = row.values.except(:created, :updated)
            values = values.except(:embedding, :embedding_vector) if row.is_a?(tasker_models::Function)
            values
          end

          def tasker_graph_json_valid?(graph:, **)
            fields = graph[:functions].flat_map { |row| row.values_at(:args, :definition) }
            fields.concat(graph[:relationships].flat_map { |row| row.values_at(:options, :conditions) })
            fields.compact.all? do |value|
              next true if value.is_a?(String) && value.strip.empty?

              parsed = value.is_a?(String) ? json_load(value) : value
              tasker_graph_value_valid?(value: parsed)
            end
          end

          def tasker_graph_value_valid?(value:, **)
            case value
            when Hash
              keys = value.keys.map(&:to_s)
              keys.uniq.length == keys.length && value.values.all? { |item| tasker_graph_value_valid?(value: item) }
            when Array
              value.all? { |item| tasker_graph_value_valid?(value: item) }
            when Float
              value.finite?
            when String
              value.valid_encoding?
            when Integer, TrueClass, FalseClass, NilClass, Symbol, Time, DateTime
              true
            else
              false
            end
          end

          def tasker_bound_binding(task:, context: {}, payload: tasker_stored_payload(task: task), **)
            unless payload.is_a?(Hash) && payload.key?(:entry_binding)
              if context.key?(:entry_binding) || task[:bound_submission_key] ||
                 (tasker_canonical_payload?(payload: payload) && payload.keys.intersect?(%i[relationship_snapshot target_revision]))
                raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: task, reason: :chain_binding_mismatch)
              end

              return
            end

            binding = payload[:entry_binding]
            if tasker_binding_shape_valid?(binding: binding) && tasker_binding_context_matches?(binding: binding, task: task, context: context) &&
               tasker_binding_root_matches?(binding: binding, task: task)
              return binding
            end

            raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: task, reason: :chain_binding_mismatch)
          end

          def tasker_binding_shape_valid?(binding:, **)
            required = %i[chain_id chain_name root_function_id scope_kind scope_ref tenant_id graph_revision]
            return false unless binding.is_a?(Hash) && (required - binding.keys).empty?
            return false unless %i[chain_id root_function_id].all? { |key| binding[key].is_a?(Integer) && binding[key].positive? }
            return false unless %i[chain_name scope_kind scope_ref].all? { |key| binding[key].is_a?(String) && !binding[key].strip.empty? }
            return false unless binding[:graph_revision].is_a?(String) && binding[:graph_revision].match?(/\A[0-9a-f]{64}\z/)

            tasker_graph_value_valid?(value: binding)
          end

          def tasker_binding_context_matches?(binding:, task:, context:, **)
            return false unless binding[:tenant_id] == task[:tenant_id]
            return false if context.key?(:tenant_id) && context[:tenant_id] != task[:tenant_id]
            return false if context.key?(:chain_id) && context[:chain_id] != binding[:chain_id]
            return true unless context.key?(:entry_binding)

            context[:entry_binding].is_a?(Hash) && tasker_graph_value_valid?(value: context[:entry_binding]) &&
              json_load(json_dump(context[:entry_binding])) == binding
          end

          def tasker_binding_root_matches?(binding:, task:, **)
            return task[:function_id] == binding[:root_function_id] if task[:parent_id].nil?

            root = task[:master_id] && tasker_models::Task[task[:master_id]]
            return false unless root && !root[:parent_id] && root[:tenant_id] == task[:tenant_id] && root[:function_id] == binding[:root_function_id]

            payload = tasker_stored_payload(task: root.values)
            payload.is_a?(Hash) && payload[:entry_binding] == binding
          end

          def tasker_check_graph!(task:, binding:, **)
            snapshot = tasker_graph_snapshot(chain_id: binding[:chain_id], tenant_id: binding[:tenant_id])
            reason = snapshot[:reason] unless snapshot[:success]
            reason ||= :graph_revision_mismatch if snapshot[:graph_revision] != binding[:graph_revision]
            reason ||= :chain_binding_mismatch if snapshot.dig(:graph, :chain, :name) != binding[:chain_name]
            return snapshot unless reason

            raise Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch.new(task: task, reason: reason)
          end

          def tasker_submission_input!(function_id:, tenant_id:, idempotency_key:, args:, entry_binding:, **)
            raise ArgumentError, 'function_id must be a positive Integer' unless function_id.is_a?(Integer) && function_id.positive?
            raise ArgumentError, 'tenant_id must be a String or nil' unless tenant_id.nil? || tenant_id.is_a?(String)
            raise ArgumentError, 'idempotency_key must be a nonempty String' unless idempotency_key.is_a?(String) && !idempotency_key.strip.empty?
            raise ArgumentError, 'args must be a Hash' unless args.is_a?(Hash)
            raise ArgumentError, 'entry_binding must be a Hash' unless entry_binding.is_a?(Hash)
          end

          def tasker_submission_matches?(task:, args:, entry_binding:, local: nil, **)
            payload = tasker_stored_payload(task: task)
            return false unless tasker_canonical_payload?(payload: payload)

            saved_local = payload[:message_type] == 'local'
            return false unless local.nil? || saved_local == local
            return false unless saved_local || payload[:message_type] == Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic)
            return false unless task[:parent_id].nil? && task[:relationship_id].nil?
            return false unless tasker_graph_value_valid?(value: entry_binding)
            return false unless payload[:entry_binding] == json_load(json_dump(entry_binding))
            return false unless tasker_bound_binding(task: task)
            return false unless json_load(task[:function_args]) == json_load(json_dump(args))
            return tasker_local_root_matches?(task: task, dispatch: payload) if saved_local

            tasker_submission_target_matches?(task: task, options: payload[:options], args: args,
                                              entry_binding: json_load(json_dump(entry_binding)))
          rescue Legion::Extensions::Tasker::Helpers::TaskFinder::UnsupportedDispatch, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_tasker_submission, task_id: task[:id])
            false
          end

          def tasker_submission_target_matches?(task:, options:, args:, entry_binding:, **)
            return false unless options[:function_id] == task[:function_id] && options[:args] == json_load(json_dump(args))
            return false unless options[:task_id].nil? || options[:task_id] == task[:id]
            return false unless options[:tenant_id] == task[:tenant_id] && options[:chain_id] == entry_binding[:chain_id]
            return false unless %i[function runner_class runner_routing_key routing_key exchange].all? do |field|
              options[field].is_a?(String) && !options[field].strip.empty?
            end

            options[:runner_routing_key] == options[:routing_key]
          end

          def tasker_submission_receipt(task:, **)
            payload = tasker_stored_payload(task: task)
            options = payload.fetch(:options)
            evidence = payload[:publication]
            identity = { task_id: task[:id], task: task, status: task[:status], created: false }
            if payload[:message_type] == 'local'
              local = identity.merge(published: false, publication_status: :not_published)
              return local.merge(success: false, reason: :local_dispatch_rejected) if task[:status] == task_status(name: :blocked)

              # Only the original submitter observed pool acceptance. A retained
              # task proves admission without asserting that the block ran.
              return local.merge(success: true)
            end
            if evidence.is_a?(Hash) && tasker_publication_identity_matches?(evidence: evidence, options: options)
              if evidence[:accepted] == true && evidence[:status] == 'accepted'
                return identity.merge(success: true, published: true, publication_status: :confirmed)
              end
              if evidence[:accepted] == false && %w[unroutable nacked encryption_not_ready payload_too_large tenant_quota_exceeded].include?(evidence[:status])
                return identity.merge(success: false, published: false, publication_status: :not_published, reason: evidence[:status].to_sym)
              end
            end
            identity.merge(success: false, published: nil, publication_status: :unknown, reason: :publication_unknown)
          end

          def tasker_publication_identity_matches?(evidence:, options:, **)
            return false unless evidence.keys.sort == %i[accepted correlation_id exchange message_id routing_key status]

            %i[message_id correlation_id exchange routing_key].all? do |field|
              options.key?(field) && !options[field].nil? && evidence[field] == options[field]
            end
          end

          def tasker_claim_record_valid?(execution:, **)
            execution.is_a?(Hash) && execution.keys.sort == %i[attempt_id execution_token] &&
              execution.values.all? { |value| value.is_a?(String) && !value.empty? && value.bytesize <= 128 }
          end
        end
      end
    end
  end
end

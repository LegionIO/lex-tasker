# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/technical_recovery'

module Legion
  module Extensions
    module Tasker
      module Actor
        class FetchDelayedPush < Legion::Extensions::Actors::Every
          # Every serializes this timer's ticks. Keep each cursor local to its actor.
          def args
            @technical_recovery ||= Legion::Extensions::Tasker::Helpers::TechnicalRecovery.new
            { technical_recovery: @technical_recovery }
          end

          def runner_function
            'push'
          end

          def runner_class
            Legion::Extensions::Tasker::Runners::FetchDelayed
          end

          def check_subtask?
            false
          end

          def generate_task?
            false
          end

          def use_runner?
            false
          end

          def time
            settings.fetch(:delayed_poll_interval_seconds)
          end
        end
      end
    end
  end
end

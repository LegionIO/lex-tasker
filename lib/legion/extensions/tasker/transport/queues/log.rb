# frozen_string_literal: true

require 'legion/extensions/tasker'
require 'legion/transport'

module Legion
  module Extensions
    module Tasker
      module Transport
        module Queues
          class Log < Legion::Transport::Queue
            def queue_name
              'task.log'
            end
          end
        end
      end
    end
  end
end

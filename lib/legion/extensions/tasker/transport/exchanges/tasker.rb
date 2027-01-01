# frozen_string_literal: true

require 'legion/transport'
require 'legion/transport/exchanges/task'

module Legion
  module Extensions
    module Tasker
      module Transport
        module Exchanges
          class Tasker < Legion::Transport::Exchanges::Task
          end
        end
      end
    end
  end
end

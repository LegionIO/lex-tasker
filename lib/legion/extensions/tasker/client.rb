# frozen_string_literal: true

require 'legion/extensions/tasker/helpers/task_finder'

module Legion
  module Extensions
    module Tasker
      class Client
        include Legion::Settings::Helper
        include Legion::Extensions::Tasker::Helpers::TaskFinder

        def initialize(data_model: nil, **)
          @data_model = data_model
          log.debug { "action=client_initialize models_injected=#{!data_model.nil?}" }
        end

        def models_class
          tasker_models
        end

        def segments
          [:tasker]
        end
      end
    end
  end
end

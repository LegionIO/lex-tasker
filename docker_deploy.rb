#!/usr/bin/env ruby
# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path('lib', __dir__))
require 'legion/extensions/tasker/version'
require 'legion/logging'
require 'legion/logging/helper'

module TaskerDockerRelease
  extend Legion::Logging::Helper

  def self.run(**)
    version = Legion::Extensions::Tasker::VERSION
    image = "legionio/lex-tasker:v#{version}"
    latest = 'legionio/lex-tasker:latest'
    log.info "action=docker_release status=building image=#{image}"
    system('docker', 'build', '--tag', image, '.', exception: true)
    log.info "action=docker_release status=publishing image=#{image}"
    system('docker', 'push', image, exception: true)
    system('docker', 'tag', image, latest, exception: true)
    system('docker', 'push', latest, exception: true)
    log.info "action=docker_release status=completed image=#{image}"
  rescue RuntimeError, SystemCallError => e
    handle_exception(e, level: :error, handled: false, operation: :docker_release)
    raise
  end
end

if $PROGRAM_NAME == __FILE__
  Legion::Logging.setup
  TaskerDockerRelease.run
end

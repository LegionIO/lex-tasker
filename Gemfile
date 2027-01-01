# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

companion_root = File.expand_path('.ci-dependencies', __dir__)
%w[legion-settings legion-data legion-transport].each do |name|
  path = File.join(companion_root, name)
  gem name, path: path if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
end

gem 'bundler', '>= 2'
gem 'legionio', '>= 1.9.52'
gem 'lex-scheduler', '>= 0.4.8', require: false
gem 'pg'
gem 'rake'
gem 'rspec'
gem 'rspec_junit_formatter'
gem 'rubocop'
gem 'rubocop-legion', '~> 0.1'
gem 'simplecov', '>= 1.3.3'
gem 'sqlite3'

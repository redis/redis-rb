# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

gem 'minitest'
gem 'rake'
gem 'rubocop', '~> 1.88.0'
gem 'mocha'

gem 'hiredis-client'

# Optional at runtime (see lib/redis/observability.rb); the OTel metrics gems need Ruby 3.3.
gem 'opentelemetry-metrics-sdk' if RUBY_VERSION >= '3.3'

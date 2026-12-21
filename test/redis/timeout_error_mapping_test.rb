# frozen_string_literal: true

require "minitest/autorun"
require "redis"
require_relative "../support/redis_mock"

# Regression tests for timeout class translation (issue #1427).
# Standalone on purpose: these checks do not need a running Redis server.
class TestTimeoutErrorMapping < Minitest::Test
  def test_all_timeout_errors_map_to_redis_timeout_with_message
    timeout_classes = [
      RedisClient::TimeoutError,
      RedisClient::ReadTimeoutError,
      RedisClient::WriteTimeoutError,
      RedisClient::CheckoutTimeoutError,
    ]

    timeout_classes.each do |klass|
      message = "timeout from #{klass}"
      raised = assert_raises(Redis::TimeoutError) do
        Redis::Client.translate_error!(klass.new(message))
      end

      assert_equal message, raised.message
    end
  end

  def test_write_timeout_inside_watch_is_not_masked_by_unwatch_failure
    RedisMock.start(unwatch: ->(*_) { nil }) do |port|
      redis = Redis.new(port: port)

      error = assert_raises(Redis::TimeoutError) do
        redis.watch("key") do
          raise Redis::TimeoutError, "write timeout"
        end
      end
      assert_equal "write timeout", error.message
    ensure
      redis&.close
    end
  end
end

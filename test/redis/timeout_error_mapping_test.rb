# frozen_string_literal: true

require "minitest/autorun"
require "redis"

# Regression tests for timeout class translation (issue #1427).
# Standalone on purpose: these checks do not need a running Redis server.
class TestTimeoutErrorMapping < Minitest::Test
  def test_all_timeout_errors_map_to_redis_timeout_with_message
    timeout_classes = [RedisClient::TimeoutError, RedisClient::ReadTimeoutError]
    timeout_classes << RedisClient::WriteTimeoutError if defined?(RedisClient::WriteTimeoutError)
    timeout_classes << RedisClient::CheckoutTimeoutError if defined?(RedisClient::CheckoutTimeoutError)

    timeout_classes.each do |klass|
      message = "timeout from #{klass}"
      raised = assert_raises(Redis::TimeoutError) do
        Redis::Client.translate_error!(klass.new(message))
      end

      assert_equal message, raised.message
    end
  end
end

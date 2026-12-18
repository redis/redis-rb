# frozen_string_literal: true

require "minitest/autorun"
require "redis"

# Regression tests for timeout class translation (issue #1427).
# Standalone on purpose: these checks do not need a running Redis server.
class TestTimeoutErrorMapping < Minitest::Test
  def test_write_timeout_is_a_redis_timeout
    skip "redis-client has no WriteTimeoutError" unless defined?(RedisClient::WriteTimeoutError)

    error = RedisClient::WriteTimeoutError.new("write timed out")
    raised = assert_raises(Redis::TimeoutError) { Redis::Client.translate_error!(error) }

    assert_equal "write timed out", raised.message
  end

  def test_base_and_checkout_timeouts_are_redis_timeouts
    timeout_classes = [RedisClient::TimeoutError]
    timeout_classes << RedisClient::CheckoutTimeoutError if defined?(RedisClient::CheckoutTimeoutError)

    timeout_classes.each do |klass|
      assert_raises(Redis::TimeoutError) { Redis::Client.translate_error!(klass.new("timed out")) }
    end
  end
end

# frozen_string_literal: true

require "minitest/autorun"
require "redis"
require_relative "../support/redis_mock"

# Regression tests for subscription error translation and connected? (issue #1428).
# Standalone on purpose: these checks do not need a running Redis server.
class TestSubscriptionErrors < Minitest::Test
  def test_pubsub_connection_error_is_a_redis_error
    assert_subscription_connection_error(:subscribe, "news", :message)
  end

  def test_psubscribe_connection_error_is_a_redis_error
    assert_subscription_connection_error(:psubscribe, "news*", :pmessage)
  end

  def test_ssubscribe_connection_error_is_a_redis_error
    assert_subscription_connection_error(:ssubscribe, "news", :smessage)
  end

  def test_unsubscribe_server_error_is_a_redis_error
    RedisMock.start_with_handler(pubsub_handler(unsubscribe_reply: "-ERR unsubscribe rejected")) do |port|
      redis = Redis.new(port: port)

      error = assert_raises(Redis::CommandError) do
        redis.subscribe("news") do |on|
          on.subscribe { redis.unsubscribe("news") }
          on.message {}
        end
      end
      assert_match(/unsubscribe rejected/, error.message)
    ensure
      redis&.close
    end
  end

  def test_connected_is_true_while_subscribed
    subscribed = Queue.new

    RedisMock.start_with_handler(pubsub_handler) do |port|
      redis = Redis.new(port: port)
      thread = Thread.new do
        redis.subscribe("news") do |on|
          on.subscribe { |_channel, _count| subscribed << true }
          on.message {}
        end
      end

      assert subscribed.pop(timeout: 2), "expected the subscribe acknowledgement"

      assert_equal true, redis.connected?,
                   "Redis#connected? must not call a missing method on the subscription wrapper"

      redis.unsubscribe("news")
      thread.join(2)
      refute thread.alive?, "the subscription thread should stop after unsubscribe"
    ensure
      redis&.close
      thread&.join(2)
    end
  end

  private

  def assert_subscription_connection_error(method, channel, callback)
    RedisMock.start(method => ->(*_) { :close }) do |port|
      redis = Redis.new(port: port)

      error = assert_raises(Redis::ConnectionError) do
        redis.public_send(method, channel) { |on| on.public_send(callback) {} }
      end
      assert_kind_of Redis::BaseError, error
    ensure
      redis&.close
    end
  end

  # Minimal RESP2/RESP3 server: HELLO and CLIENT SETINFO succeed, SUBSCRIBE is
  # acknowledged, and UNSUBSCRIBE either reports a count of zero or returns
  # the supplied error reply.
  def pubsub_handler(unsubscribe_reply: nil)
    lambda do |session|
      while (line = session.gets)
        argc = line[1..-3].to_i
        argv = Array.new(argc) do
          bytes = session.gets[1..-3].to_i
          arg = session.read(bytes)
          session.read(2)
          arg
        end

        case argv.first.downcase
        when "hello"
          session.write("+OK\r\n")
        when "subscribe"
          channel = argv[1]
          session.write("*3\r\n$9\r\nsubscribe\r\n$#{channel.bytesize}\r\n#{channel}\r\n:1\r\n")
        when "unsubscribe"
          if unsubscribe_reply
            session.write("#{unsubscribe_reply}\r\n")
          else
            channel = argv[1]
            session.write("*3\r\n$11\r\nunsubscribe\r\n$#{channel.bytesize}\r\n#{channel}\r\n:0\r\n")
          end
        else
          session.write("+OK\r\n")
        end
      end
    end
  end
end

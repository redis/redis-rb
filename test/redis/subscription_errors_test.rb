# frozen_string_literal: true

require "minitest/autorun"
require "redis"
require_relative "../support/redis_mock"

# Regression tests for subscription error translation and connected? (issue #1428).
# Standalone on purpose: these checks do not need a running Redis server.
class TestSubscriptionErrors < Minitest::Test
  def test_pubsub_connection_error_is_a_redis_error
    commands = { subscribe: ->(*_) { :close } }

    RedisMock.start(commands) do |port|
      redis = Redis.new(port: port)

      error = assert_raises(Redis::ConnectionError) do
        redis.subscribe("news") { |on| on.message {} }
      end
      assert_kind_of Redis::BaseError, error
    ensure
      redis&.close
    end
  end

  def test_connected_is_true_while_subscribed
    subscribed = Queue.new

    RedisMock.start_with_handler(pubsub_handler(subscribed)) do |port|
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

  # Minimal RESP2/RESP3 server: HELLO and CLIENT SETINFO succeed, SUBSCRIBE is
  # acknowledged, and UNSUBSCRIBE reports a count of zero.
  def pubsub_handler(_subscribed)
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
          channel = argv[1]
          session.write("*3\r\n$11\r\nunsubscribe\r\n$#{channel.bytesize}\r\n#{channel}\r\n:0\r\n")
        else
          session.write("+OK\r\n")
        end
      end
    end
  end
end

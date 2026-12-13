# frozen_string_literal: true

require "minitest/autorun"
require "redis"
require_relative "../support/redis_mock"

# Connection, timeout and pub/sub defects found in the protocol layer.
# Standalone on purpose: these regressions do not need a running Redis server.
class TestAudit2Protocol < Minitest::Test
  def test_inherit_socket_reaches_the_transport_config
    redis = Redis.new(port: 1, inherit_socket: true)

    assert_equal true, redis._client.config.inherit_socket,
                 "the transport must see inherit_socket, not only the wrapper"
    assert redis.dup._client.config.inherit_socket, "dup must keep inherit_socket"

    refute Redis.new(port: 1)._client.config.inherit_socket

    # Sentinel clients don't implement inherit_socket!; construction must still accept the option.
    sentinel = Redis.new(name: "mymaster", sentinels: [{ host: "127.0.0.1", port: 1 }],
                         inherit_socket: true)
    assert_instance_of Redis, sentinel
    assert_instance_of Redis, sentinel.dup
  end

  def test_inherit_socket_survives_the_resp2_fallback_rebuild
    commands = {
      hello: ->(*_) { "-ERR unknown command 'HELLO'" },
      ping: ->(*_) { "+PONG" },
    }

    RedisMock.start(commands) do |port|
      redis = Redis.new(port: port, protocol: 3, inherit_socket: true)

      assert_equal "PONG", redis.ping
      assert_equal 2, redis._client.protocol
      assert_equal true, redis._client.config.inherit_socket,
                   "the rebuilt RESP2 client must keep inherit_socket"
    ensure
      redis&.close
    end
  end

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
  def pubsub_handler(subscribed)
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

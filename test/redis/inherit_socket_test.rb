# frozen_string_literal: true

require "minitest/autorun"
require "redis"
require_relative "../support/redis_mock"

# Regression tests for inherit_socket reaching the transport config (issue #1426).
# Standalone on purpose: these checks do not need a running Redis server.
class TestInheritSocket < Minitest::Test
  def test_inherit_socket_reaches_the_transport_config
    redis = Redis.new(port: 1, inherit_socket: true)

    assert_equal true, redis._client.config.inherit_socket,
                 "the transport must see inherit_socket, not only the wrapper"
    assert redis.dup._client.config.inherit_socket, "dup must keep inherit_socket"

    refute Redis.new(port: 1)._client.config.inherit_socket

    # Sentinel clients don't implement inherit_socket!; construction must still accept the option.
    sentinel = Redis.new(name: "mymaster", sentinels: [{ host: "127.0.0.1", port: 1 }],
                         inherit_socket: true)
    assert_equal true, sentinel._client.config.inherit_socket
    assert_equal true, sentinel.dup._client.config.inherit_socket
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
end

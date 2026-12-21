# frozen_string_literal: true

require "helper"

# Regression tests for credentials set with AUTH surviving reconnects and forks (issue #909).
class TestAuthReconnect < Minitest::Test
  include Helper::Client

  def test_acl_credentials_from_auth_survive_a_reconnect
    target_version "6.0.0" do
      with_acl do |username, password|
        redis = _new_client(reconnect_attempts: 0)
        assert_equal "OK", redis.auth(username, password)

        redis._client.close
        assert_equal "PONG", redis.ping
        assert_raises(Redis::PermissionError) { redis.set("auth-reconnect:key", "value") }
      ensure
        redis&.close
      end
    end
  end

  def test_raw_auth_credentials_survive_a_reconnect
    target_version "6.0.0" do
      with_acl do |username, password|
        redis = _new_client(reconnect_attempts: 0)
        assert_equal "OK", redis.call("AUTH", username, password)

        redis._client.close
        assert_equal "PONG", redis.ping
        assert_raises(Redis::PermissionError) { redis.set("auth-reconnect:key", "value") }
      ensure
        redis&.close
      end
    end
  end

  def test_acl_credentials_from_auth_survive_a_fork
    skip "fork is not supported" unless Process.respond_to?(:fork)

    target_version "6.0.0" do
      with_acl do |username, password|
        redis = _new_client
        assert_equal "OK", redis.auth(username, password)

        read, write = IO.pipe
        pid = fork do
          read.close
          begin
            result = begin
              redis.set("auth-reconnect:fork", "value")
              "allowed"
            rescue Redis::PermissionError
              "denied"
            end
            write.write(result)
          ensure
            write.close
            redis.close
          end
          exit! 0
        end
        write.close
        result = read.read
        read.close
        Process.wait(pid)

        assert_equal "denied", result
      ensure
        redis&.close
      end
    end
  end

  def test_password_only_auth_survives_a_reconnect
    target_version "6.0.0" do
      admin = _new_client
      redis = _new_client(reconnect_attempts: 0)
      assert_equal "PONG", redis.ping

      admin.acl("SETUSER", "default", ">mysecret")
      begin
        assert_equal "OK", redis.auth("mysecret")

        redis._client.close
        assert_equal "PONG", redis.ping
      ensure
        admin.acl("SETUSER", "default", "nopass")
      end
    ensure
      redis&.close
      admin&.close
    end
  end
end

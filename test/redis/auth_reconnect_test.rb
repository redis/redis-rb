# frozen_string_literal: true

require "helper"

# Regression tests for credentials set with AUTH surviving reconnects and forks (issue #909).
class TestAuthReconnect < Minitest::Test
  include Helper::Client

  def with_auth_user
    admin = _new_client
    username = "auth-reconnect-#{object_id}"
    password = "auth-reconnect-password"
    admin.acl("SETUSER", username, "reset", "on", ">#{password}", "~*", "+@all")
    yield admin, username, password
  ensure
    admin&.acl("DELUSER", username) if username
    admin&.close
  end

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

  def test_unconfigured_selection_survives_auth_and_reconnect
    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:selected-db"
        redis = _new_client(db: 0, reconnect_attempts: 0)
        assert_equal "OK", redis.select(14)
        assert_equal "OK", redis.auth(username, password)
        assert_equal "OK", redis.set(key, "value")

        redis._client.close
        assert_equal "value", redis.get(key)

        admin.select(14)
        assert_equal "value", admin.get(key)
      ensure
        admin.select(14)
        admin.del(key)
        admin.select(0)
        admin.del(key)
        redis&.close
      end
    end
  end

  def test_unconfigured_selection_survives_auth_and_fork
    skip "fork is not supported" unless Process.respond_to?(:fork)

    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:selected-db-fork"
        redis = _new_client(db: 0)
        assert_equal "OK", redis.select(14)
        assert_equal "OK", redis.auth(username, password)
        admin.select(14)
        admin.set(key, "value")

        read, write = IO.pipe
        pid = fork do
          read.close
          begin
            write.write(redis.get(key).to_s)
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

        assert_equal "value", result
      ensure
        admin.select(14)
        admin.del(key)
        admin.select(0)
        admin.del(key)
        redis&.close
      end
    end
  end

  def test_auth_preserves_an_active_watch
    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:watch"
        redis = _new_client(reconnect_attempts: 0)
        admin.set(key, "initial")

        redis.watch(key) do |watched|
          admin.set(key, "modified")
          assert_equal "OK", watched.auth(username, password)
          result = watched.multi do |multi|
            multi.set(key, "committed")
          end
          assert_nil result, "the active WATCH must still abort after AUTH"
        end
        assert_equal "modified", redis.get(key)
      ensure
        redis&.close
        admin.del(key)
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

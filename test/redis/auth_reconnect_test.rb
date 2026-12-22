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

  def test_acl_credentials_from_auth_in_pipeline_survive_a_reconnect
    target_version "6.0.0" do
      with_acl do |username, password|
        redis = _new_client(reconnect_attempts: 0)
        result = redis.pipelined { |pipeline| pipeline.auth(username, password) }
        assert_equal ["OK"], result

        redis._client.close
        assert_equal "PONG", redis.ping
        assert_raises(Redis::PermissionError) { redis.set("auth-reconnect:pipeline", "value") }
      ensure
        redis&.close
      end
    end
  end

  def test_acl_credentials_from_auth_in_pipeline_survive_a_fork
    skip "fork is not supported" unless Process.respond_to?(:fork)

    target_version "6.0.0" do
      with_acl do |username, password|
        redis = _new_client
        result = redis.pipelined { |pipeline| pipeline.auth(username, password) }
        assert_equal ["OK"], result

        assert_equal "denied", fork_auth_result(redis, "auth-reconnect:pipeline-fork")
      ensure
        redis&.close
      end
    end
  end

  def test_acl_credentials_from_auth_in_transaction_survive_a_reconnect
    target_version "6.0.0" do
      with_acl do |username, password|
        redis = _new_client(reconnect_attempts: 0)
        result = redis.multi { |transaction| transaction.auth(username, password) }
        assert_equal ["OK"], result

        redis._client.close
        assert_equal "PONG", redis.ping
        assert_raises(Redis::PermissionError) { redis.set("auth-reconnect:transaction", "value") }
      ensure
        redis&.close
      end
    end
  end

  def test_acl_credentials_from_auth_in_transaction_survive_a_fork
    skip "fork is not supported" unless Process.respond_to?(:fork)

    target_version "6.0.0" do
      with_acl do |username, password|
        redis = _new_client
        result = redis.multi { |transaction| transaction.auth(username, password) }
        assert_equal ["OK"], result

        assert_equal "denied", fork_auth_result(redis, "auth-reconnect:transaction-fork")
      ensure
        redis&.close
      end
    end
  end

  def test_acl_credentials_from_auth_in_transaction_inside_pipeline_survive_a_reconnect
    target_version "6.0.0" do
      with_acl do |username, password|
        redis = _new_client(reconnect_attempts: 0)
        redis.pipelined do |pipeline|
          pipeline.multi { |transaction| transaction.auth(username, password) }
        end

        redis._client.close
        assert_equal "PONG", redis.ping
        assert_raises(Redis::PermissionError) do
          redis.set("auth-reconnect:pipeline-transaction", "value")
        end
      ensure
        redis&.close
      end
    end
  end

  def test_raw_transaction_auth_survives_a_reconnect
    target_version "6.0.0" do
      with_acl do |username, password|
        redis = _new_client(reconnect_attempts: 0)
        assert_equal "OK", redis.call("MULTI")
        assert_equal "QUEUED", redis.auth(username, password)
        assert_equal ["OK"], redis.call("EXEC")

        redis._client.close
        assert_equal "PONG", redis.ping
        assert_raises(Redis::PermissionError) { redis.set("auth-reconnect:raw-transaction", "value") }
      ensure
        redis&.close
      end
    end
  end

  def test_selection_and_auth_in_pipeline_survive_a_reconnect
    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:pipeline-selected-db"
        redis = _new_client(db: 0, reconnect_attempts: 0)
        result = redis.pipelined do |pipeline|
          pipeline.select(14)
          pipeline.auth(username, password)
        end
        assert_equal ["OK", "OK"], result

        redis._client.close
        assert_equal "OK", redis.set(key, "value")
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

  def test_selection_and_auth_in_transaction_survive_a_reconnect
    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:transaction-selected-db"
        redis = _new_client(db: 0, reconnect_attempts: 0)
        result = redis.multi do |transaction|
          transaction.select(14)
          transaction.auth(username, password)
        end
        assert_equal ["OK", "OK"], result

        redis._client.close
        assert_equal "OK", redis.set(key, "value")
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

  def test_aborted_transaction_auth_is_not_remembered
    target_version "6.0.0" do
      admin = _new_client
      with_acl do |username, password|
        key = "auth-reconnect:aborted-transaction"
        admin.set(key, "initial")
        redis = _new_client(reconnect_attempts: 0)
        redis.watch(key) do
          admin.set(key, "modified")
          result = redis.multi { |transaction| transaction.auth(username, password) }
          assert_nil result
        end

        redis._client.close
        assert_equal "OK", redis.set(key, "default-user")
      ensure
        admin&.del(key) if key
        admin&.close
        redis&.close
      end
    end
  end

  def test_failed_auth_in_pipeline_is_not_remembered
    target_version "6.0.0" do
      admin = _new_client
      with_acl do |username, _password|
        key = "auth-reconnect:failed-pipeline"
        redis = _new_client(reconnect_attempts: 0)
        assert_raises(Redis::CannotConnectError) do
          redis.pipelined { |pipeline| pipeline.auth(username, "wrong-password") }
        end

        redis._client.close
        assert_equal "OK", redis.set(key, "value")
      ensure
        admin&.del(key) if key
        admin&.close
        redis&.close
      end
    end
  end

  def test_discarded_auth_in_raw_transaction_is_not_remembered
    target_version "6.0.0" do
      admin = _new_client
      with_acl do |username, _password|
        key = "auth-reconnect:raw-discard"
        redis = _new_client(reconnect_attempts: 0)
        assert_equal "OK", redis.call("MULTI")
        assert_equal "QUEUED", redis.auth(username, "wrong-password")
        assert_equal "OK", redis.call("DISCARD")

        redis._client.close
        assert_equal "OK", redis.set(key, "value")
      ensure
        admin&.del(key) if key
        admin&.close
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

  def test_auth_replaces_url_credentials_on_reconnect_and_dup
    target_version "6.0.0" do
      admin = _new_client
      old_username = "auth-url-old-#{object_id}"
      new_username = "auth-url-new-#{object_id}"
      admin.acl("SETUSER", old_username, "reset", "on", ">old-password", "~*", "+@all")
      admin.acl("SETUSER", new_username, "reset", "on", ">new-password", "~*", "+@all")

      url = "redis://#{old_username}:old-password@127.0.0.1:#{PORT}/#{DB}"
      redis = Redis.new(url: url, reconnect_attempts: 0, protocol: PROTOCOL)
      assert_equal "PONG", redis.ping
      assert_equal "OK", redis.auth(new_username, "new-password")

      admin.acl("DELUSER", old_username)
      redis._client.close
      assert_equal "PONG", redis.ping

      duplicate = redis.dup
      assert_equal "PONG", duplicate.ping
    ensure
      duplicate&.close
      redis&.close
      admin&.acl("DELUSER", old_username, new_username)
      admin&.close
    end
  end

  def test_password_only_auth_clears_url_username
    target_version "6.0.0" do
      admin = _new_client
      old_username = "auth-url-default-#{object_id}"
      admin.acl("SETUSER", old_username, "reset", "on", ">old-password", "~*", "+@all")
      admin.acl("SETUSER", "default", ">default-password")
      begin
        url = "redis://#{old_username}:old-password@127.0.0.1:#{PORT}/#{DB}"
        redis = Redis.new(url: url, reconnect_attempts: 0, protocol: PROTOCOL)
        assert_equal "PONG", redis.ping
        assert_equal "OK", redis.auth("default-password")

        admin.acl("DELUSER", old_username)
        assert_equal "PONG", redis.dup.ping
        redis._client.close
        assert_equal "PONG", redis.ping
      ensure
        admin.acl("SETUSER", "default", "nopass")
      end
    ensure
      redis&.close
      admin&.acl("DELUSER", old_username)
      admin&.close
    end
  end

  def test_sentinel_auth_updates_master_credentials_and_selected_db
    target_version "6.0.0" do
      master_auth = []
      master_selects = []
      sentinel_auth = []
      master = {
        auth: ->(*args) { master_auth << args; "+OK" },
        select: ->(db) { master_selects << db; "+OK" },
        role: ->(*_) { ["master"] },
      }
      sentinel = lambda do |master_port|
        {
          auth: ->(*args) { sentinel_auth << args; "+OK" },
          sentinel: lambda do |command, *_args|
            case command
            when "get-master-addr-by-name" then ["127.0.0.1", master_port.to_s]
            when "sentinels" then []
            else raise "Unexpected command #{command}"
            end
          end,
        }
      end

      RedisMock.start(master) do |master_port|
        RedisMock.start(sentinel.call(master_port)) do |sentinel_port|
          url = "redis://olduser:oldpass@master1/#{DB}"
          redis = Redis.new(
            url: url,
            sentinels: [{ host: "127.0.0.1", port: sentinel_port }],
            role: :master,
            sentinel_username: "suser",
            sentinel_password: "spass",
            reconnect_attempts: 0,
            protocol: PROTOCOL,
          )
          assert redis.ping
          assert_equal [["olduser", "oldpass"]], master_auth
          assert_equal "OK", redis.select(14)
          assert_equal "OK", redis.auth("newuser", "newpassword")

          master_auth.clear
          master_selects.clear
          redis._client.close
          assert redis.ping
          assert_equal [["newuser", "newpassword"]], master_auth
          assert_equal ["14"], master_selects

          master_auth.clear
          master_selects.clear
          redis._client.config.reset
          redis._client.close
          assert redis.ping
          assert_equal [["newuser", "newpassword"]], master_auth
          assert_equal ["14"], master_selects
          refute_empty sentinel_auth
          assert(sentinel_auth.all? { |args| args == ["suser", "spass"] })
        ensure
          redis&.close
        end
      end
    end
  end

  def test_reconnect_before_auth_refreshes_selected_database
    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:reconnect-db"
        redis = _new_client(db: 0, username: username, password: password, reconnect_attempts: 0)
        assert_equal "OK", redis.select(1)
        redis.close
        assert_equal "OK", redis.auth(username, password)

        assert_equal "OK", redis.set(key, "live")
        admin.select(0)
        assert_equal "live", admin.get(key)
        admin.select(1)
        assert_nil admin.get(key)

        redis._client.close
        assert_equal "OK", redis.set(key, "after")
        admin.select(0)
        assert_equal "after", admin.get(key)
        admin.select(1)
        assert_nil admin.get(key)
      ensure
        admin.select(1)
        admin.del(key)
        admin.select(0)
        admin.del(key)
        redis&.close
      end
    end
  end

  def test_discarded_select_in_raw_transaction_is_not_remembered
    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:raw-discard-select"
        redis = _new_client(db: 0, username: username, password: password, reconnect_attempts: 0)
        assert_equal "OK", redis.auth(username, password)
        assert_equal "OK", redis.call("MULTI")
        assert_equal "QUEUED", redis.select(14)
        assert_equal "OK", redis.call("DISCARD")

        redis._client.close
        assert_equal "OK", redis.set(key, "value")
        admin.select(0)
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

  def test_queued_coerced_replies_do_not_shift_state_command_indices
    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:queued-coerced"
        set_key = "auth-reconnect:queued-coerced-set"
        redis = _new_client(db: 0, reconnect_attempts: 0)
        assert_equal "OK", redis.call("MULTI")
        assert_equal true, redis.sadd?(set_key, "value")
        assert_equal "QUEUED", redis.select(14)
        assert_equal "QUEUED", redis.auth(username, password)
        assert_equal [1, "OK", "OK"], redis.call("EXEC")

        redis._client.close
        assert_equal "OK", redis.set(key, "value")
        admin.select(14)
        assert_equal "value", admin.get(key)
        admin.select(0)
        assert_nil admin.get(key)
      ensure
        admin.select(14)
        admin.del(key)
        admin.del(set_key)
        admin.select(0)
        admin.del(key)
        admin.del(set_key)
        redis&.close
      end
    end
  end

  def test_queued_blocking_command_does_not_shift_state_command_indices
    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:queued-blocking"
        redis = _new_client(db: 0, reconnect_attempts: 0)
        assert_equal "OK", redis.call("MULTI")
        assert_equal "QUEUED", redis.blpop("auth-reconnect:missing-list", 0)
        assert_equal "QUEUED", redis.select(14)
        assert_equal "QUEUED", redis.auth(username, password)
        assert_equal [nil, "OK", "OK"], redis.call("EXEC")

        redis._client.close
        assert_equal "OK", redis.set(key, "value")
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

  def test_auth_after_pipeline_error_survives_a_reconnect
    target_version "6.0.0" do
      with_acl do |username, password|
        redis = _new_client(reconnect_attempts: 0)
        assert_raises(Redis::CommandError) do
          redis.pipelined do |pipeline|
            pipeline.call("doesnt_exist")
            pipeline.auth(username, password)
          end
        end

        redis._client.close
        assert_equal "PONG", redis.ping
        assert_raises(Redis::PermissionError) { redis.set("auth-reconnect:pipeline-error", "value") }
      ensure
        redis&.close
      end
    end
  end

  def test_raw_transaction_in_pipeline_remembers_auth_and_select
    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:pipeline-raw-transaction"
        set_key = "auth-reconnect:pipeline-raw-set"
        redis = _new_client(db: 0, reconnect_attempts: 0)
        result = redis.pipelined do |pipeline|
          pipeline.call("MULTI")
          pipeline.sadd?(set_key, "value")
          pipeline.select(14)
          pipeline.auth(username, password)
          pipeline.call("EXEC")
        end
        assert_equal "OK", result[0]
        assert_equal [1, "OK", "OK"], result.last

        redis._client.close
        assert_equal "OK", redis.set(key, "value")
        admin.select(14)
        assert_equal "value", admin.get(key)
      ensure
        admin.select(14)
        admin.del(key)
        admin.del(set_key)
        admin.select(0)
        admin.del(key)
        admin.del(set_key)
        redis&.close
      end
    end
  end

  def test_block_multi_auth_after_error_remembers_last_successful_auth
    target_version "6.0.0" do
      admin = _new_client
      first_username = "auth-reconnect-multi-first-#{object_id}"
      second_username = "auth-reconnect-multi-second-#{object_id}"
      password = "auth-reconnect-password"
      [first_username, second_username].each do |username|
        admin.acl("SETUSER", username, "reset", "on", ">#{password}", "~*", "+@all")
      end
      redis = _new_client(username: first_username, password: password, reconnect_attempts: 0)
      redis.set("auth-reconnect:multi-non-integer", "value")
      first = failed = last = nil

      begin
        assert_raises(Redis::CommandError) do
          redis.multi do |transaction|
            first = transaction.auth(first_username, password)
            failed = transaction.incr("auth-reconnect:multi-non-integer")
            last = transaction.auth(second_username, password)
          end
        end

        assert_equal "OK", first.value
        assert_raises(Redis::FutureNotReady) { failed.value }
        assert_raises(Redis::FutureNotReady) { last.value }
        assert_equal second_username, redis.call("ACL", "WHOAMI")

        redis._client.close
        assert_equal second_username, redis.call("ACL", "WHOAMI")
      ensure
        redis&.close
        admin&.acl("DELUSER", first_username, second_username)
        admin&.close
      end
    end
  end

  def test_raw_symbol_auth_and_select_are_remembered
    target_version "6.0.0" do
      with_auth_user do |admin, username, password|
        key = "auth-reconnect:symbol-selected-db"
        redis = _new_client(db: 0, reconnect_attempts: 0)
        assert_equal "OK", redis.call(:SELECT, 14)
        assert_equal "OK", redis.call(:AUTH, username, password)

        redis._client.close
        assert_equal "OK", redis.set(key, "value")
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

  private

  def fork_auth_result(redis, key)
    read, write = IO.pipe
    pid = fork do
      read.close
      begin
        result = begin
          redis.set(key, "value")
          "allowed"
        rescue Redis::PermissionError
          "denied"
        rescue StandardError => error
          "error: #{error.class}: #{error.message}"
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
    result
  end
end

# frozen_string_literal: true

require "helper"
require "timeout"

# Regression tests for selected database tracking and typed subscription defaults (issue #1431).
class TestSelectedDb < Minitest::Test
  include Helper::Client

  def setup
    super
    @original_flags = r.config(:get, "notify-keyspace-events")["notify-keyspace-events"]
    r.select(15)
    r.flushdb
  end

  def teardown
    if @original_flags
      begin
        r.config(:set, "notify-keyspace-events", @original_flags)
      rescue StandardError
        nil
      end
    end
    super
  end

  def test_typed_subscription_defaults_to_client_db
    r.config(:set, "notify-keyspace-events", "KEA")
    key = "selected-db:#{object_id}:k"
    queue = Queue.new
    manager = r.keyspace_notifications
    manager.subscribe_keyevent("set") { |notification| queue << notification if notification.key == key }

    r.set(key, "v")

    notification = Timeout.timeout(5) { queue.pop }
    assert_equal :keyevent, notification.family
    assert_equal 15, notification.db
    assert_equal key, notification.key
  ensure
    manager&.close
  end

  def test_typed_subscription_reads_a_sentinel_clients_selected_db
    redis = Redis.new(name: "mymaster", sentinels: [{ host: "127.0.0.1", port: 1 }], db: 15,
                      reconnect_attempts: 0)
    manager = redis.keyspace_notifications

    assert_equal 15, manager.send(:db_for, nil),
                 "discovery must not be started just to read the selected db"
  ensure
    manager&.close
    redis&.close
  end

  def test_typed_subscription_follows_select_after_connect
    redis = _new_client(reconnect_attempts: 0)
    redis.select(14)

    assert_equal 14, redis.connection[:db]
    manager = redis.keyspace_notifications

    assert_equal 14, manager.send(:db_for, nil),
                 "the manager must follow the active database, not the startup one"
  ensure
    manager&.close
    redis&.close
  end

  def test_selected_db_resets_when_transport_reconnects
    redis = _new_client(reconnect_attempts: 0)
    redis.select(0)
    redis._client.close

    assert_equal 15, redis.selected_db,
                 "a reconnect returns to the configured database, not the previous SELECT"
    assert_equal 15, redis.dup.selected_db

    redis.ping

    assert_equal 15, redis.selected_db,
                 "the reconnect happened, so the tracker must follow the configured database"
    assert_equal 15, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_follows_a_raw_select_call
    redis = _new_client(reconnect_attempts: 0)
    redis.call("SELECT", 0)

    assert_equal 0, redis.selected_db
    assert_equal 0, redis.dup.selected_db

    redis.call(:select, 15)

    assert_equal 15, redis.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_follows_raw_select_calls_in_a_pipeline_and_transaction
    redis = _new_client(reconnect_attempts: 0)
    redis.pipelined { |pipeline| pipeline.call("SELECT", 14) }

    assert_equal 14, redis.selected_db

    redis.multi { |transaction| transaction.call(:select, 15) }

    assert_equal 15, redis.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_follows_select_inside_a_pipeline
    redis = _new_client(reconnect_attempts: 0)
    redis.pipelined { |pipeline| pipeline.select(0) }

    assert_equal 0, redis.selected_db
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_follows_select_inside_a_transaction
    redis = _new_client(reconnect_attempts: 0)
    redis.multi { |transaction| transaction.select(0) }

    assert_equal 0, redis.selected_db
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_follows_select_inside_a_transaction_nested_in_a_pipeline
    redis = _new_client(reconnect_attempts: 0)
    redis.pipelined do |pipeline|
      pipeline.multi { |transaction| transaction.select(14) }
    end

    assert_equal 14, redis.selected_db
    assert_equal 14, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_ignores_select_in_an_aborted_transaction
    redis = _new_client(reconnect_attempts: 0)
    key = "selected-db:#{object_id}:watch"
    redis.watch(key)
    redis.set(key, "changed")
    result = redis.multi { |transaction| transaction.select(0) }

    assert_nil result
    assert_equal 15, redis.selected_db,
                 "an aborted transaction must not change the tracked database"
    assert_equal 15, redis.dup.selected_db
  ensure
    redis&.del(key)
    redis&.close
  end

  def test_selected_db_ignores_failed_select_inside_a_pipeline
    redis = _new_client(reconnect_attempts: 0)

    assert_raises(Redis::CommandError) do
      redis.pipelined { |pipeline| pipeline.select(-1) }
    end
    assert_equal 15, redis.selected_db,
                 "a failed SELECT must not change the tracked database"

    results = redis.pipelined(exception: false) { |pipeline| pipeline.select(-1) }
    assert_kind_of RedisClient::CommandError, results.first
    assert_equal 15, redis.selected_db,
                 "a failed SELECT must not change the tracked database"
    assert_equal 15, redis.dup.selected_db

    results = redis.pipelined(exception: false) do |pipeline|
      pipeline.select(0)
      pipeline.select(-1)
    end
    assert_kind_of RedisClient::CommandError, results.last
    assert_equal 0, redis.selected_db,
                 "the earlier successful SELECT must still be tracked"

    redis.select(15)
    assert_raises(Redis::CommandError) do
      redis.pipelined do |pipeline|
        pipeline.select(14)
        pipeline.select(-1)
      end
    end
    assert_equal 14, redis.selected_db,
                 "a raised pipeline must still track an earlier successful SELECT"
    assert_equal 14, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_all_typed_subscription_helpers_default_to_selected_db
    redis = _new_client(reconnect_attempts: 0)
    redis.select(14)
    manager = redis.keyspace_notifications
    captured = []
    manager.define_singleton_method(:subscribe) do |pattern, handler:|
      raise ArgumentError, "handler expected" unless handler.respond_to?(:call)

      captured << pattern
    end

    manager.subscribe_keyspace("k") { |_| }
    manager.subscribe_keyevent("set") { |_| }
    manager.subscribe_subkeyspace("k") { |_| }
    manager.subscribe_subkeyevent("hset") { |_| }
    manager.subscribe_subkeyspaceitem("k", "f") { |_| }
    manager.subscribe_subkeyspaceevent("hset", "k") { |_| }

    channels = Redis::KeyspaceNotifications::Channels
    assert_equal [
      channels.keyspace("k", db: 14),
      channels.keyevent("set", db: 14),
      channels.subkeyspace("k", db: 14),
      channels.subkeyevent("hset", db: 14),
      channels.subkeyspaceitem("k", "f", db: 14),
      channels.subkeyspaceevent("hset", "k", db: 14)
    ], captured
  ensure
    manager&.close
    redis&.close
  end

  def test_typed_subscription_explicit_db_wins_over_selected_db
    redis = _new_client(reconnect_attempts: 0)
    redis.select(0)
    manager = redis.keyspace_notifications

    assert_equal 0, manager.send(:db_for, 0)
    assert_equal "*", manager.send(:db_for, "*")
    assert_equal 15, manager.send(:db_for, 15)
  ensure
    manager&.close
    redis&.close
  end

  def test_dup_keeps_an_explicit_database_override
    redis = _new_client(reconnect_attempts: 0)
    redis.select(0)
    duplicate = redis.dup(db: 15)

    assert_equal 15, duplicate.selected_db,
                 "an explicit db override must win over the inherited selection"
  ensure
    duplicate&.close
    redis&.close
  end

  def test_selected_db_resets_when_transport_reconnects_within_a_call
    redis = _new_client(reconnect_attempts: 1)
    admin = Redis.new(port: PORT, db: 15)
    redis.select(14)
    client_id = redis.call("CLIENT", "ID")
    admin.call("CLIENT", "KILL", "ID", client_id.to_s, "SKIPME", "yes")

    assert_equal "PONG", redis.ping,
                 "the command must reconnect and retry after the socket is killed"
    assert_equal 15, redis.selected_db,
                 "a reconnect inside a call restores the configured database"
    assert_equal 15, redis.dup.selected_db
  ensure
    admin&.close
    redis&.close
  end

  def test_selected_db_ignores_select_in_an_aborted_transaction_nested_in_a_pipeline
    redis = _new_client(reconnect_attempts: 0)
    key = "selected-db:#{object_id}:nested-watch"
    redis.watch(key)
    redis.set(key, "changed")
    result = redis.pipelined do |pipeline|
      pipeline.multi do |transaction|
        transaction.select(0)
      end
    end

    assert_nil result.last
    assert_equal 15, redis.selected_db,
                 "an aborted nested transaction must not change the tracked database"
    assert_equal 15, redis.dup.selected_db
  ensure
    redis&.del(key)
    redis&.close
  end

  def test_selected_db_resets_after_reset
    redis = _new_client(reconnect_attempts: 0)
    redis.select(14)

    assert_equal "RESET", redis.reset
    assert_equal 0, redis.selected_db
    assert_equal 0, redis.dup.selected_db

    redis.pipelined { |pipeline| pipeline.select(14) }
    results = redis.pipelined { |pipeline| pipeline.reset }
    assert_equal ["RESET"], results
    assert_equal 0, redis.selected_db,
                 "RESET in a pipeline must restore DB 0"
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_case_insensitive_symbol_selects
    redis = _new_client(reconnect_attempts: 0)

    redis.call(:SELECT, 14)
    assert_equal 14, redis.selected_db

    redis.SELECT(0)
    assert_equal 0, redis.selected_db

    redis.pipelined { |pipeline| pipeline.call(:SELECT, 14) }
    assert_equal 14, redis.selected_db

    redis.multi { |transaction| transaction.SELECT(0) }
    assert_equal 0, redis.selected_db
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_select_after_error_in_a_pipeline
    redis = _new_client(reconnect_attempts: 0)

    assert_raises(Redis::CommandError) do
      redis.pipelined do |pipeline|
        pipeline.call("DOESNOTEXIST")
        pipeline.select(14)
      end
    end
    assert_equal 14, redis.selected_db,
                 "a successful SELECT after a failing pipeline command must be tracked"
    assert_equal 14, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_select_after_error_in_a_transaction
    redis = _new_client(reconnect_attempts: 0)
    key = "selected-db:#{object_id}:transaction-error"
    redis.set(key, "not-an-integer")

    assert_raises(Redis::CommandError) do
      redis.multi do |transaction|
        transaction.incr(key)
        transaction.select(14)
      end
    end
    assert_equal 14, redis.selected_db,
                 "a successful SELECT after a failing transaction command must be tracked"
    assert_equal 14, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_select_after_error_in_a_nested_transaction
    redis = _new_client(reconnect_attempts: 0)
    key = "selected-db:#{object_id}:nested-error"
    redis.set(key, "not-an-integer")

    assert_raises(Redis::CommandError) do
      redis.pipelined do |pipeline|
        pipeline.multi do |transaction|
          transaction.incr(key)
          transaction.select(14)
        end
      end
    end
    assert_equal 14, redis.selected_db,
                 "a successful SELECT after a failing nested transaction command must be tracked"
    assert_equal 14, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_raw_transaction_selects_only_after_exec
    redis = _new_client(reconnect_attempts: 0)

    redis.call("MULTI")
    assert_equal "QUEUED", redis.select(0)
    assert_equal "OK", redis.call("DISCARD")
    assert_equal 15, redis.selected_db,
                 "a discarded raw transaction must not change the tracked database"
    assert_equal 15, redis.dup.selected_db

    redis.call("MULTI")
    assert_equal "QUEUED", redis.select(0)
    assert_equal ["OK"], redis.call("EXEC")
    assert_equal 0, redis.selected_db,
                 "a SELECT executed by raw EXEC must be tracked"
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_select_when_a_reply_converter_raises
    redis = _new_client(reconnect_attempts: 0)

    error = assert_raises(RuntimeError) do
      redis.pipelined do |pipeline|
        pipeline.call("SELECT", 14) { raise "decode failed" }
      end
    end
    assert_equal "decode failed", error.message
    assert_equal 14, redis.selected_db,
                 "a pipeline SELECT must be tracked before its converter raises"
    assert_equal 14, redis.dup.selected_db

    error = assert_raises(RuntimeError) do
      redis.call("SELECT", 15) { raise "decode failed" }
    end
    assert_equal "decode failed", error.message
    assert_equal 15, redis.selected_db,
                 "a direct SELECT must be tracked before its converter raises"
    assert_equal 15, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_select_after_a_reply_converter_raises_in_a_pipeline
    redis = _new_client(reconnect_attempts: 0)

    error = assert_raises(RuntimeError) do
      redis.pipelined do |pipeline|
        pipeline.call("GET", "missing-key") { raise "decode failed" }
        pipeline.select(14)
      end
    end
    assert_equal "decode failed", error.message
    assert_equal 14, redis.selected_db,
                 "a later SELECT must still be tracked when an earlier converter raises"
    assert_equal 14, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_raw_transaction_selects_in_a_pipeline
    redis = _new_client(reconnect_attempts: 0)
    results = redis.pipelined do |pipeline|
      pipeline.call("MULTI")
      pipeline.select(14)
      pipeline.call("EXEC")
    end

    assert_equal ["OK", "QUEUED", ["OK"]], results
    assert_equal 14, redis.selected_db,
                 "a SELECT executed by a pipelined raw EXEC must be tracked"
    assert_equal 14, redis.dup.selected_db

    redis.pipelined do |pipeline|
      pipeline.call("MULTI")
      pipeline.select(0)
      pipeline.call("DISCARD")
    end
    assert_equal 14, redis.selected_db,
                 "a SELECT discarded by a pipelined raw transaction must not be tracked"
    assert_equal 14, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_counts_blocking_commands_in_raw_transaction_positions
    redis = _new_client(reconnect_attempts: 0)
    key = "selected-db:#{object_id}:blocking-position"
    redis.del(key)

    redis.call("MULTI")
    assert_equal "QUEUED", redis.blpop(key, timeout: 1)
    assert_equal "QUEUED", redis.select(14)
    assert_equal [nil, "OK"], redis.call("EXEC")
    assert_equal 14, redis.selected_db,
                 "a queued blocking command must count before SELECT in the EXEC reply"
    assert_equal 14, redis.dup.selected_db

    redis.call("MULTI")
    assert_equal "QUEUED", redis.blpop(key, timeout: 1)
    assert_equal "QUEUED", redis.select(15)
    assert_equal [nil, "OK"], redis.call("EXEC")
    assert_equal 15, redis.selected_db

    redis.pipelined do |pipeline|
      pipeline.call("MULTI")
      pipeline.blpop(key, timeout: 1)
      pipeline.select(0)
      pipeline.call("EXEC")
    end
    assert_equal 0, redis.selected_db,
                 "a pipelined blocking command must count before SELECT in the EXEC reply"
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.del(key)
    redis&.close
  end

  def test_selected_db_ignores_select_after_a_reply_converter_reconnects
    redis = _new_client(reconnect_attempts: 0)
    redis.select(0)

    redis.pipelined do |pipeline|
      pipeline.call("GET", "missing-key") do
        redis.close
        redis.ping
      end
      pipeline.select(1)
    end

    assert_equal 15, redis.selected_db,
                 "the SELECT ran on the old socket, so the replacement connection must stay on DB 15"
    assert_equal 15, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_raw_transaction_selects_across_pipeline_boundaries
    redis = _new_client(reconnect_attempts: 0)
    key = "selected-db:#{object_id}:cross-pipeline"

    redis.call("MULTI")
    assert_equal(["QUEUED"], redis.pipelined { |pipeline| pipeline.select(14) })
    assert_equal 15, redis.selected_db, "a queued SELECT must wait for EXEC"
    assert_equal ["OK"], redis.call("EXEC")
    assert_equal 14, redis.selected_db
    assert_equal 14, redis.dup.selected_db

    redis.pipelined do |pipeline|
      pipeline.call("MULTI")
      pipeline.set(key, "value")
      pipeline.select(0)
    end
    assert_equal 14, redis.selected_db, "a SELECT queued in a pipeline must wait for EXEC"
    assert_equal ["OK", "OK"], redis.call("EXEC")
    assert_equal 0, redis.selected_db,
                 "EXEC outside the pipeline must settle the queued SELECT"
    assert_equal 0, redis.dup.selected_db

    redis.call("MULTI")
    redis.set(key, "second")
    redis.pipelined do |pipeline|
      pipeline.get(key)
      pipeline.select(14)
    end
    assert_equal ["OK", "second", "OK"], redis.call("EXEC")
    assert_equal 14, redis.selected_db,
                 "positions must count commands queued before the pipeline"
    assert_equal 14, redis.dup.selected_db

    redis.call("MULTI")
    assert_equal(["QUEUED"], redis.pipelined { |pipeline| pipeline.select(0) })
    assert_equal "OK", redis.call("DISCARD")
    assert_equal 14, redis.selected_db,
                 "a discarded raw transaction must leave the tracked database unchanged"

    redis.call("MULTI")
    assert_equal(["QUEUED"], redis.pipelined { |pipeline| pipeline.select(15) })
    assert_equal([["OK"]], redis.pipelined { |pipeline| pipeline.call("EXEC") })
    assert_equal 15, redis.selected_db,
                 "EXEC in a later pipeline must settle a previously queued SELECT"

    redis.call("MULTI")
    assert_equal(["QUEUED"], redis.pipelined { |pipeline| pipeline.select(0) })
    results = redis.pipelined do |pipeline|
      pipeline.call("EXEC")
      pipeline.select(14)
    end
    assert_equal [["OK"], "OK"], results
    assert_equal 14, redis.selected_db,
                 "a pipeline command after EXEC must win over the transaction SELECT"
    assert_equal 14, redis.dup.selected_db
  ensure
    redis&.del(key)
    redis&.close
  end

  def test_selected_db_keeps_reentrant_reply_converter_selections
    redis = _new_client(reconnect_attempts: 0)

    redis.pipelined do |pipeline|
      pipeline.call("SELECT", 14) { redis.select(0) }
    end
    assert_equal 0, redis.selected_db,
                 "a reentrant SELECT from a pipeline converter must win over the pipeline SELECT"
    assert_equal 0, redis.dup.selected_db

    redis.pipelined do |pipeline|
      pipeline.call("SELECT", 14) { redis.select(0) }
      pipeline.select(15)
    end
    assert_equal 0, redis.selected_db,
                 "a later pipeline reply must not overwrite a reentrant SELECT made after the batch executed"
    assert_equal 0, redis.dup.selected_db

    redis.multi do |transaction|
      transaction.call("SELECT", 14) { redis.select(15) }
    end
    assert_equal 15, redis.selected_db,
                 "a reentrant SELECT from a transaction converter must win over the transaction SELECT"
    assert_equal 15, redis.dup.selected_db

    redis.pipelined do |pipeline|
      pipeline.multi do |transaction|
        transaction.call("SELECT", 14) { redis.select(0) }
      end
    end
    assert_equal 0, redis.selected_db,
                 "a reentrant SELECT from a nested transaction converter must win"
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_keeps_synthesized_exec_selections_in_command_order
    redis = _new_client(reconnect_attempts: 0)

    redis.pipelined do |pipeline|
      pipeline.call("MULTI")
      pipeline.select(1)
      pipeline.call("EXEC")
      pipeline.call("MULTI")
      pipeline.select(2)
      pipeline.call("EXEC")
      pipeline.select(3)
      pipeline.call("MULTI")
      pipeline.select(4)
      pipeline.call("EXEC")
    end

    assert_equal 4, redis.selected_db,
                 "the last raw transaction SELECT must win over an earlier standalone SELECT"
    assert_equal 4, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_settles_nested_selection_but_skips_converters_after_an_outer_error
    redis = _new_client(reconnect_attempts: 0)
    side_effects = []

    assert_raises(Redis::CommandError) do
      redis.pipelined do |pipeline|
        pipeline.call("DOESNOTEXIST")
        pipeline.multi do |transaction|
          transaction.call("SELECT", 14) { side_effects << :select }
          transaction.call("PING") { side_effects << :ping }
        end
      end
    end

    assert_empty side_effects,
                 "a deferred pipeline error must skip later reply converters"
    assert_equal 14, redis.selected_db,
                 "a nested SELECT must still be settled before the pipeline raises"
    assert_equal 14, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_reset_in_a_pipeline_clears_a_raw_transaction
    redis = _new_client(reconnect_attempts: 0)
    redis.select(0)

    redis.call("MULTI")
    assert_equal(["QUEUED"], redis.pipelined { |pipeline| pipeline.select(14) })
    assert_equal(["RESET"], redis.pipelined { |pipeline| pipeline.reset })
    assert_equal 0, redis.selected_db
    assert_equal 0, redis.dup.selected_db

    assert_raises(Redis::CommandError) do
      redis.call("EXEC")
    end

    redis.call("MULTI")
    assert_equal "QUEUED", redis.select(14)
    assert_equal ["OK"], redis.call("EXEC")
    assert_equal 14, redis.selected_db,
                 "a new raw transaction must work after RESET cleared the previous one"
  ensure
    redis&.close
  end

  def test_selected_db_ignores_raw_transaction_select_when_a_converter_reconnects
    redis = _new_client(reconnect_attempts: 0)
    redis.select(0)
    key = "selected-db:#{object_id}:raw-reconnect"

    redis.call("MULTI")
    assert_equal "QUEUED", redis.select(14)
    redis.pipelined do |pipeline|
      pipeline.call("GET", key) do
        redis._client.close
        redis.ping
      end
      pipeline.call("EXEC")
    end

    assert_equal 15, redis.selected_db,
                 "the raw transaction ran on the old socket, so the replacement must stay on DB 15"
    assert_equal 15, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_preserves_raw_transaction_after_non_aborting_error
    redis = _new_client(reconnect_attempts: 0)

    redis.call("MULTI")
    assert_equal "QUEUED", redis.select(14)
    assert_raises(Redis::CommandError) do
      redis.call("MULTI")
    end
    assert_equal ["OK"], redis.call("EXEC")
    assert_equal 14, redis.selected_db,
                 "a rejected nested MULTI must not clear the active raw transaction"
    assert_equal 14, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_stages_raw_transaction_before_running_reply_converters
    redis = _new_client(reconnect_attempts: 0)
    redis.select(0)
    redis.call("MULTI")

    redis.pipelined do |pipeline|
      pipeline.call("PING") { redis.call("EXEC") }
      pipeline.select(1)
    end

    assert_equal 1, redis.selected_db,
                 "a converter's EXEC must see the SELECT queued later in the same pipeline"
    assert_equal 1, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_dup_honors_database_in_url_override
    redis = Redis.new(url: "redis://localhost:#{PORT}/0", driver: ENV["DRIVER"], protocol: PROTOCOL, timeout: TIMEOUT)
    duplicate = redis.dup(url: "redis://localhost:#{PORT}/2")

    assert_equal 2, duplicate.selected_db
  ensure
    duplicate&.close
    redis&.close
  end

  def test_selected_db_is_visible_to_pipeline_reply_converters
    redis = _new_client(reconnect_attempts: 0)
    redis.select(0)
    converter_db = nil

    redis.pipelined do |pipeline|
      pipeline.call("SELECT", 1) { converter_db = redis.dup.selected_db }
    end

    assert_equal 1, converter_db,
                 "a reply converter must see the database selected by the completed batch"
    assert_equal 1, redis.selected_db
    assert_equal 1, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_immediate_reset_inside_a_transaction_batch
    redis = _new_client(reconnect_attempts: 0)
    redis.select(14)

    assert_raises(Redis::CommandError) do
      redis.pipelined do |pipeline|
        pipeline.multi { |transaction| transaction.reset }
      end
    end

    assert_equal 0, redis.selected_db,
                 "RESET executes immediately inside MULTI and must be tracked"
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_tracks_immediate_reset_in_a_standalone_transaction
    redis = _new_client(reconnect_attempts: 0)
    redis.select(14)

    assert_raises(Redis::CommandError) do
      redis.multi { |transaction| transaction.reset }
    end

    assert_equal 0, redis.selected_db,
                 "RESET executes immediately inside standalone MULTI and must be tracked"
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_settles_standalone_immediate_selections_from_actual_replies
    redis = _new_client(reconnect_attempts: 0)
    redis.select(14)

    assert_raises(Redis::CommandError) do
      redis.multi do |transaction|
        transaction.reset
        transaction.select(-1)
      end
    end
    assert_equal 0, redis.selected_db,
                 "a rejected SELECT after RESET must leave the socket database at 0"
    assert_equal 0, redis.dup.selected_db

    assert_raises(Redis::CommandError) do
      redis.multi do |transaction|
        transaction.reset
        transaction.select(1)
      end
    end
    assert_equal 1, redis.selected_db,
                 "a successful SELECT after RESET must be tracked from its actual reply"
    assert_equal 1, redis.dup.selected_db

    redis_mock(reset: -> { "-NOPERM reset denied" },
               exec: -> { "-EXECABORT Transaction discarded because of previous errors." }) do |mocked|
      mocked.select(14)
      assert_raises(Redis::CommandError) do
        mocked.multi { |transaction| transaction.reset }
      end
      assert_equal 14, mocked.selected_db,
                   "a rejected RESET must not change the tracked database"
      assert_equal 14, mocked.dup.selected_db
    end
  ensure
    redis&.close
  end

  def test_selected_db_snapshots_mutable_raw_select_argument
    redis = _new_client(reconnect_attempts: 0)
    db = +"14"
    redis.call("MULTI")
    assert_equal "QUEUED", redis.call("SELECT", db)
    db.replace("0")
    assert_equal ["OK"], redis.call("EXEC")
    assert_equal 14, redis.selected_db,
                 "a mutated argument must not change a raw SELECT queued by a call"
    assert_equal 14, redis.dup.selected_db

    redis.call("MULTI")
    db = +"0"
    assert_equal(["QUEUED"], redis.pipelined { |pipeline| pipeline.call("SELECT", db) })
    db.replace("14")
    assert_equal ["OK"], redis.call("EXEC")
    assert_equal 0, redis.selected_db,
                 "a mutated argument must not change a raw SELECT queued by a pipeline"
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_snapshots_mutable_standalone_transaction_select_argument
    redis = _new_client(reconnect_attempts: 0)
    duplicate = nil
    key = "selected-db:#{object_id}:staged-select"
    db = +"14"
    result = redis.multi do |transaction|
      transaction.call("SELECT", db)
      db.replace("0")
    end

    assert_equal ["OK"], result
    assert_equal 14, redis.selected_db,
                 "the tracked database must match the SELECT sent by the transaction"
    assert_equal 14, redis.dup.selected_db

    redis.set(key, "value")
    duplicate = redis.dup
    assert_equal "value", duplicate.get(key),
                 "the transaction must have selected DB 14 before recording it"
  ensure
    begin
      redis&.del(key)
      duplicate&.del(key)
    rescue StandardError
      nil
    end
    duplicate&.close
    redis&.close
  end

  def test_selected_db_discards_canceled_standalone_transaction_replies
    redis = _new_client(reconnect_attempts: 0)
    duplicate = nil
    key = "selected-db:#{object_id}:canceled-select"
    result = redis.multi do |transaction|
      transaction.select(1)
      transaction.reset
      transaction.call("MULTI")
      transaction.select(2)
    end

    assert_equal ["OK"], result
    assert_equal 2, redis.selected_db,
                 "RESET must discard earlier queued replies before indexing final EXEC replies"
    assert_equal 2, redis.dup.selected_db

    redis.set(key, "value")
    duplicate = redis.dup
    assert_equal "value", duplicate.get(key),
                 "the restarted transaction must have selected DB 2 before recording it"
  ensure
    begin
      redis&.del(key)
      duplicate&.del(key)
    rescue StandardError
      nil
    end
    duplicate&.close
    redis&.close
  end

  def test_selected_db_follows_select_queued_through_enclosing_pipeline_in_multi
    redis = _new_client(reconnect_attempts: 0)
    duplicate = nil
    key = "selected-db:#{object_id}:pipeline-multi"
    redis.pipelined do |pipeline|
      pipeline.multi do |transaction|
        transaction.set(key, "first")
        transaction.set(key, "second")
        pipeline.select(14)
      end
    end

    assert_equal 14, redis.selected_db,
                 "a SELECT queued through the enclosing pipeline must settle at EXEC"
    assert_equal 14, redis.dup.selected_db
    redis.set(key, "value")
    duplicate = redis.dup
    assert_equal "value", duplicate.get(key),
                 "the mixed transaction must have selected DB 14 before recording it"
  ensure
    begin
      redis&.del(key)
      duplicate&.del(key)
    rescue StandardError
      nil
    end
    duplicate&.close
    redis&.close
  end

  def test_selected_db_discards_canceled_nested_pipeline_transaction_replies
    redis = _new_client(reconnect_attempts: 0)
    duplicate = nil
    key = "selected-db:#{object_id}:nested-canceled"
    redis.pipelined do |pipeline|
      pipeline.multi do |transaction|
        transaction.select(1)
        transaction.reset
        transaction.call("MULTI")
        transaction.select(2)
      end
    end

    assert_equal 2, redis.selected_db,
                 "nested transaction EXEC replies must map only to surviving queued commands"
    assert_equal 2, redis.dup.selected_db
    redis.set(key, "value")
    duplicate = redis.dup
    assert_equal "value", duplicate.get(key),
                 "the restarted nested transaction must have selected DB 2 before recording it"
  ensure
    begin
      redis&.del(key)
      duplicate&.del(key)
    rescue StandardError
      nil
    end
    duplicate&.close
    redis&.close
  end

  def test_selected_db_settles_before_raising_standalone_transaction_converter_error
    redis = _new_client(reconnect_attempts: 0)
    redis.select(14)

    error = assert_raises(RuntimeError) do
      redis.multi do |transaction|
        transaction.call("SELECT", 0) { raise "decode failed" }
        transaction.call("PING")
      end
    end

    assert_equal "decode failed", error.message
    assert_equal 0, redis.selected_db,
                 "the transaction SELECT must be settled before raising a converter error"
    assert_equal 0, redis.dup.selected_db
  ensure
    redis&.close
  end

  def test_selected_db_snapshots_mutable_pipeline_select_argument
    redis = _new_client(reconnect_attempts: 0)
    duplicate = nil
    key = "selected-db:#{object_id}:pipeline-select"
    db = +"14"
    result = redis.pipelined do |pipeline|
      pipeline.select(db)
      db.replace("0")
    end

    assert_equal ["OK"], result
    assert_equal 14, redis.selected_db,
                 "the tracked database must match the SELECT sent by the pipeline"
    assert_equal 14, redis.dup.selected_db

    redis.set(key, "value")
    duplicate = redis.dup
    assert_equal "value", duplicate.get(key),
                 "the pipeline must have selected DB 14 before recording it"

    db = +"0"
    result = redis.pipelined do |pipeline|
      pipeline.multi do |transaction|
        transaction.select(db)
        db.replace("14")
      end
    end

    assert_equal ["OK", "QUEUED", ["OK"]], result
    assert_equal 0, redis.selected_db,
                 "the tracked database must match the nested transaction SELECT"
    redis.set(key, "nested")
    duplicate.close
    duplicate = redis.dup
    assert_equal "nested", duplicate.get(key),
                 "the nested transaction must have selected DB 0 before recording it"
  ensure
    begin
      redis&.del(key)
      duplicate&.del(key)
    rescue StandardError
      nil
    end
    duplicate&.close
    redis&.close
  end
end

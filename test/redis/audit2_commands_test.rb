# frozen_string_literal: true

require "helper"
require "timeout"

# Audit 2026-12: command and data-path fixes.
class TestAudit2Commands < Minitest::Test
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

  def test_zset_store_commands_accept_splat_keys
    prefix = "audit2:#{object_id}:"
    z1 = "#{prefix}z1"
    z2 = "#{prefix}z2"
    r.zadd(z1, [[1, "a"], [2, "b"]])
    r.zadd(z2, [[2, "b"], [3, "c"]])

    assert_equal 3, r.zunionstore("#{prefix}zu", z1, z2)
    assert_equal %w[a c b], r.zrange("#{prefix}zu", 0, -1)
    assert_equal 1, r.zinterstore("#{prefix}zi", z1, z2)
    assert_equal 1, r.zdiffstore("#{prefix}zd", z1, z2)
    assert_equal 3, r.zunionstore("#{prefix}zw", z1, z2, weights: [1, 2])

    # The array form must keep working.
    assert_equal 3, r.zunionstore("#{prefix}za", [z1, z2])
  end

  def test_typed_subscription_defaults_to_client_db
    r.config(:set, "notify-keyspace-events", "KEA")
    key = "audit2:#{object_id}:k"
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
    redis.select(0)
    manager = redis.keyspace_notifications

    assert_equal 0, manager.send(:db_for, nil),
                 "the manager must follow the active database, not the startup one"
    assert_equal 0, manager.instance_variable_get(:@redis).selected_db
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

  def test_lpos_returns_indexes_and_supports_options
    key = "audit2:#{object_id}:lpos"
    r.rpush(key, %w[a b a c a])

    assert_equal 0, r.lpos(key, "a")
    assert_equal 2, r.lpos(key, "a", rank: 2)
    assert_equal [0, 2, 4], r.lpos(key, "a", count: 0)
    assert_equal [0, 2], r.lpos(key, "a", count: 2)
    assert_nil r.lpos(key, "missing")
    assert_equal 4, r.lpos(key, "a", rank: -1)
    assert_equal 2, r.lpos(key, "a", rank: 2, maxlen: 3)
  end
end

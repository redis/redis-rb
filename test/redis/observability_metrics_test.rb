# frozen_string_literal: true

require "helper"
require_relative "../support/observability_helper"

class TestObservabilityMetrics < Minitest::Test
  include Helper::Client
  include ObservabilityHelper

  def test_error_returned_to_the_application
    start_metrics
    r.set("string", "value")

    assert_raises(Redis::WrongTypeError) { r.lpush("string", 1) }

    assert_equal 1, errors.size
    point = errors.first
    assert_equal 1, point.value
    assert_equal "redis", point.attributes["db.system.name"]
    assert_equal "redis-rb:#{Redis::VERSION}", point.attributes["redis.client.library"]
    assert_equal "Redis::WrongTypeError", point.attributes["error.type"]
    assert_equal "server", point.attributes["redis.client.errors.category"]
    assert_equal "WRONGTYPE", point.attributes["db.response.status_code"]
    assert_equal false, point.attributes["redis.client.errors.internal"]
    assert_equal 0, point.attributes["redis.client.operation.retry_attempts"]
    assert_equal r._client.host, point.attributes["server.address"]
    assert_equal PORT, point.attributes["server.port"]
  end

  def test_peer_address_is_reported_by_the_ruby_driver_only
    start_metrics
    r.set("string", "value")
    assert_raises(Redis::WrongTypeError) { r.lpush("string", 1) }

    attributes = errors.first.attributes
    if ENV["DRIVER"] == "hiredis"
      refute attributes.key?("network.peer.address")
    else
      assert_includes ["127.0.0.1", "::1"], attributes["network.peer.address"]
      assert_equal PORT, attributes["network.peer.port"]
    end
  end

  def test_successful_commands_count_no_error
    start_metrics

    r.set("key", "value")
    r.pipelined { |pipeline| pipeline.get("key") }
    r.multi { |transaction| transaction.get("key") }

    assert_empty errors
  end

  def test_retried_attempt_is_an_internal_error
    start_metrics
    requests = 0
    ping = lambda do
      requests += 1
      requests == 1 ? nil : "+PONG" # nil closes the connection
    end

    redis_mock({ ping: ping }, reconnect_attempts: 1) do |redis|
      assert_equal "PONG", redis.ping
    end

    assert_equal 1, errors.size
    point = errors.first
    assert_equal true, point.attributes["redis.client.errors.internal"]
    assert_equal 1, point.attributes["redis.client.operation.retry_attempts"]
    assert_equal "Redis::ConnectionError", point.attributes["error.type"]
    assert_equal "network", point.attributes["redis.client.errors.category"]
    refute point.attributes.key?("db.response.status_code")
  end

  def test_operation_failing_after_a_retry_counts_both_errors
    start_metrics
    redis = Redis.new(host: "127.0.0.1", port: 1, reconnect_attempts: 1, timeout: TIMEOUT)

    assert_raises(Redis::CannotConnectError) { redis.ping }

    assert_equal 1, errors("redis.client.errors.internal" => true).sum(&:value)
    surfaced = errors("redis.client.errors.internal" => false)
    assert_equal 1, surfaced.sum(&:value)
    assert_equal 1, surfaced.first.attributes["redis.client.operation.retry_attempts"]
    assert_equal "Redis::CannotConnectError", surfaced.first.attributes["error.type"]
    assert_equal "network", surfaced.first.attributes["redis.client.errors.category"]
    assert_equal 1, surfaced.first.attributes["server.port"]
    assert_empty create_times
  end

  def test_rejected_credentials_are_an_auth_error
    start_metrics
    redis = _new_client(username: "nobody", password: "wrong", reconnect_attempts: 0)

    assert_raises(Redis::CannotConnectError) { redis.ping }

    point = errors("redis.client.errors.internal" => false).first
    assert_equal "auth", point.attributes["redis.client.errors.category"]
    assert_equal "WRONGPASS", point.attributes["db.response.status_code"]
    assert_equal "Redis::CannotConnectError", point.attributes["error.type"]
    assert_empty create_times
  end

  def test_protocol_fallback_is_an_internal_error
    skip("the fallback only exists under RESP3") unless PROTOCOL == 3
    start_metrics
    commands = { hello: ->(*_) { "-ERR unknown command 'HELLO'" }, ping: ->(*_) { "+PONG" } }

    _, warning = capture_io do
      redis_mock(commands) { |redis| assert_equal "PONG", redis.ping }
    end
    assert_match(/falling back to RESP2/, warning)

    assert_equal 1, errors.size
    point = errors.first
    assert_equal true, point.attributes["redis.client.errors.internal"]
    assert_equal "ERR", point.attributes["db.response.status_code"]
    assert_equal "server", point.attributes["redis.client.errors.category"]
    # Only the RESP2 connection completed its handshake.
    assert_equal 1, create_times.sum(&:count)
  end

  def test_pipeline_and_transaction_errors_are_counted_once
    start_metrics
    r.set("string", "value")

    assert_raises(Redis::WrongTypeError) { r.pipelined { |pipeline| pipeline.lpush("string", 1) } }
    assert_raises(Redis::WrongTypeError) { r.multi { |transaction| transaction.lpush("string", 1) } }

    assert_equal 2, errors("error.type" => "Redis::WrongTypeError").sum(&:value)
  end

  def test_error_of_a_command_sent_inside_a_pipeline_block_is_counted_once
    start_metrics
    r.set("string", "value")

    assert_raises(Redis::WrongTypeError) { r.pipelined { r.lpush("string", 1) } }

    assert_equal 1, errors.sum(&:value)
  end

  def test_error_of_another_client_inside_a_pipeline_block_is_counted_once_for_that_client
    start_metrics
    outer = _new_client(otel_config: client_config("role" => "outer"))
    inner = _new_client(otel_config: client_config("role" => "inner"))
    inner.set("string", "value")

    assert_raises(Redis::WrongTypeError) { outer.pipelined { inner.lpush("string", 1) } }
    assert_raises(Redis::WrongTypeError) { outer.multi { inner.lpush("string", 1) } }

    assert_equal 2, errors.sum(&:value)
    assert_equal 2, errors("role" => "inner").sum(&:value)
  ensure
    outer&.close
    inner&.close
  end

  def test_recovered_himport_fieldset_loss_is_an_internal_error
    start_metrics
    sets = 0
    handler = lambda do |*args|
      next "+OK" if args.first == "PREPARE"

      sets += 1
      sets == 1 ? "-ERR no such fieldset" : "+OK"
    end

    redis_mock(himport: handler) do |redis|
      redis.himport_prepare("fs", %w[f1])
      assert_equal "OK", redis.himport_set("k", "fs", %w[v])
    end

    assert_equal 1, errors.sum(&:value)
    point = errors.first
    assert_equal true, point.attributes["redis.client.errors.internal"]
    assert_equal 1, point.attributes["redis.client.operation.retry_attempts"]
    assert_equal "ERR", point.attributes["db.response.status_code"]
  end

  def test_errors_returned_as_values_are_not_counted
    start_metrics
    r.set("string", "value")

    replies = r.pipelined(exception: false) { |pipeline| pipeline.lpush("string", 1) }

    assert_kind_of StandardError, replies.first
    assert_empty errors
  end

  def test_application_errors_are_not_counted
    start_metrics

    assert_raises(ArgumentError) { r.pipelined { raise ArgumentError, "mine" } }

    assert_empty errors
  end

  def test_create_time_on_connect_and_reconnect
    start_metrics
    redis = _new_client

    redis.ping
    assert_equal 1, create_times.sum(&:count)

    redis.close
    redis.ping

    assert_equal 1, create_times.size
    point = create_times.first
    assert_equal 2, point.count
    assert_operator point.sum, :>, 0
    assert_equal redis._client.host, point.attributes["server.address"]
    assert_equal PORT, point.attributes["server.port"]
    assert_equal DB.to_s, point.attributes["db.namespace"]
    refute point.attributes.key?("network.peer.address")
  end

  def test_only_enabled_groups_are_recorded
    start_metrics(enabled_metric_groups: [:connection_basic])
    redis = _new_client
    redis.set("string", "value")

    assert_raises(Redis::WrongTypeError) { redis.lpush("string", 1) }

    assert_empty errors
    assert_equal 1, create_times.sum(&:count)
  end

  def test_custom_attributes_of_clients_on_different_threads
    start_metrics(custom_attributes: { "env" => "test", "role" => "global" })
    clients = {
      "cache" => _new_client(otel_config: client_config("role" => "cache")),
      "queue" => _new_client(otel_config: client_config("role" => "queue")),
    }
    clients.each_value { |redis| redis.set("string", "value") }

    clients.map do |_, redis|
      Thread.new { 20.times { assert_raises(Redis::WrongTypeError) { redis.lpush("string", 1) } } }
    end.each(&:join)

    %w[cache queue].each do |role|
      assert_equal 20, errors("role" => role, "env" => "test").sum(&:value)
      assert_equal 1, create_times("role" => role, "env" => "test").sum(&:count)
    end
    assert_empty errors("role" => "global")
  end

  def test_dup_keeps_the_custom_attributes
    start_metrics
    redis = _new_client(otel_config: client_config("role" => "cache")).dup

    redis.ping

    assert_equal 1, create_times("role" => "cache").sum(&:count)
  end

  def test_client_config_alone_records_nothing
    redis = _new_client(otel_config: enabled_config)

    assert_equal "PONG", redis.ping
    refute Redis::Observability.enabled?
  end

  def test_init_applies_to_clients_created_before_it
    redis = _new_client
    redis.set("string", "value")
    start_metrics

    assert_raises(Redis::WrongTypeError) { redis.lpush("string", 1) }

    assert_equal 1, errors.sum(&:value)
  end

  def test_nothing_is_recorded_after_shutdown
    start_metrics
    r.set("string", "value")
    Redis::Observability.shutdown

    assert_raises(Redis::WrongTypeError) { r.lpush("string", 1) }
    _new_client.ping

    assert_empty errors
    assert_empty create_times
  end

  def test_clients_of_the_driver_alone_are_not_measured
    start_metrics
    client = RedisClient.config(port: PORT).new_client

    assert_equal "PONG", client.call("PING")
    assert_raises(RedisClient::CommandError) { client.call("NOSUCHCOMMAND") }
    client.close

    assert_empty create_times
    assert_empty errors
  end

  def test_commands_in_a_non_main_ractor_still_work_and_are_not_measured
    skip("Ractor tests run with the Ruby driver") if ENV["DRIVER"] == "hiredis"
    start_metrics

    ractor = silent do
      Ractor.new(_format_options(host: "127.0.0.1", protocol: PROTOCOL)) do |options|
        redis = Redis.new(options)
        redis.set("string", "value")
        begin
          redis.lpush("string", 1)
        rescue Redis::WrongTypeError => error
          error.class.name
        ensure
          redis.close
        end
      end
    end

    assert_equal "Redis::WrongTypeError", ractor.respond_to?(:value) ? ractor.value : ractor.take
    assert_empty errors
  end

  def test_a_failing_instrument_does_not_break_the_command
    skip_without_otel
    instrument = stub
    instrument.stubs(:add).raises(RuntimeError, "telemetry is down")
    instrument.stubs(:record).raises(RuntimeError, "telemetry is down")
    meter = stub(create_counter: instrument, create_histogram: instrument)
    Redis::Observability.init(enabled_config(meter_provider: stub(meter: meter)))
    redis = _new_client
    redis.set("string", "value")

    assert_equal "value", redis.get("string")
    assert_raises(Redis::WrongTypeError) { redis.lpush("string", 1) }
  end
end

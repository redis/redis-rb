# frozen_string_literal: true

require "helper"
require "open3"
require_relative "../../test/support/observability_helper"

class TestClusterObservability < Minitest::Test
  include Helper::Cluster
  include ObservabilityHelper

  def test_error_carries_the_node_that_replied
    start_metrics
    redis.set("string", "value")

    assert_raises(Redis::WrongTypeError) { redis.lpush("string", 1) }

    point = errors("redis.client.errors.internal" => false).first
    assert_equal "WRONGTYPE", point.attributes["db.response.status_code"]
    assert_equal "server", point.attributes["redis.client.errors.category"]
    assert_includes DEFAULT_PORTS, point.attributes["server.port"]
  end

  def test_followed_redirect_is_an_internal_error
    start_metrics
    redis.set("key", "value")
    # Point the client's slot table at the wrong primary, so the next command is redirected.
    router = redis._client.send(:router)
    owner = router.find_node_key([:get, "key"])
    other = router.node_keys.find { |node_key| node_key != owner }
    router.instance_variable_get(:@node).instance_variable_get(:@slots)[redis.cluster("keyslot", "key")] = other

    assert_equal "value", redis.get("key")

    point = errors("redis.client.errors.internal" => true).first
    refute_nil point, "expected the MOVED reply to be counted"
    assert_equal "MOVED", point.attributes["db.response.status_code"]
    assert_equal 1, point.attributes["redis.client.operation.retry_attempts"]
    assert_empty errors("redis.client.errors.internal" => false)
  end

  def test_duration_carries_the_last_node_and_the_followed_redirect
    start_metrics(enabled_metric_groups: [:command])
    redis.set("key", "value")
    router = redis._client.send(:router)
    owner = router.find_node_key([:get, "key"])
    other = router.node_keys.find { |node_key| node_key != owner }
    router.instance_variable_get(:@node).instance_variable_get(:@slots)[redis.cluster("keyslot", "key")] = other

    assert_equal "value", redis.get("key")
    redis.pipelined { |pipeline| pipeline.get("key") }

    point = durations("db.operation.name" => "GET").first
    assert_equal 1, point.count
    assert_equal 1, point.attributes["redis.client.operation.retry_attempts"]
    assert_equal owner.split(":").last.to_i, point.attributes["server.port"]
    assert_equal "0", point.attributes["db.namespace"]
    refute point.attributes.key?("error.type")
    assert_equal 1, durations("db.operation.name" => "PIPELINE").sum(&:count)
  end

  def test_sharded_messages_and_stream_lag
    start_metrics(enabled_metric_groups: %i[pubsub streaming])

    redis.spublish("shard", "message")
    redis.xadd("stream", { "field" => "value" })
    redis.xread("stream", "0")

    sharded = messages("redis.client.pubsub.sharded" => true, "redis.client.pubsub.channel" => "shard")
    assert_equal 1, sharded.sum(&:value)
    assert_equal 1, stream_lags("redis.client.stream.name" => "stream").sum(&:count)
  end

  def test_node_connections_record_create_time_with_the_client_attributes
    start_metrics
    client = _new_client(otel_config: client_config("role" => "cache"))

    client.set("key", "value")

    points = create_times("role" => "cache")
    refute_empty points
    points.each do |point|
      assert_includes DEFAULT_PORTS, point.attributes["server.port"]
      assert_equal "0", point.attributes["db.namespace"]
    end
  ensure
    client&.close
  end

  def test_transaction_adapter_is_hooked_when_the_cluster_gem_is_loaded_after_init
    skip_without_otel
    script = <<~RUBY
      require "opentelemetry-metrics-sdk"
      require "redis/observability"
      config = Redis::Observability::MetricsConfig.new(enabled: true)
      provider = OpenTelemetry::SDK::Metrics::MeterProvider.new
      Redis::Observability.init(Redis::Observability::OTelConfig.new(metrics: config, meter_provider: provider))
      require "redis-clustering"
      print Redis::Cluster::TransactionAdapter.ancestors.include?(Redis::Observability::TransactionAdapterHook)
    RUBY
    load_path = [File.expand_path("../../lib", __dir__), File.expand_path("../lib", __dir__)]

    output, status = Open3.capture2e(RbConfig.ruby, *load_path.flat_map { |path| ["-I", path] }, "-e", script)

    assert status.success?, output
    assert_equal "true", output
  end

  def test_watched_transaction_is_an_operation
    start_metrics(custom_attributes: { "env" => "test" })
    redis.set("{key}string", "value")

    assert_raises(Redis::WrongTypeError) do
      redis.watch("{key}string") do |client|
        client.multi { |transaction| transaction.lpush("{key}string", 1) }
      end
    end

    assert_equal 1, errors("error.type" => "Redis::WrongTypeError", "env" => "test").sum(&:value)
  end
end

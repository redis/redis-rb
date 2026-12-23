# frozen_string_literal: true

require "helper"
require "redis/observability"

class TestObservability < Minitest::Test
  MetricsConfig = Redis::Observability::MetricsConfig
  OTelConfig = Redis::Observability::OTelConfig

  def teardown
    Redis::Observability.shutdown
  end

  def test_metrics_config_defaults
    config = MetricsConfig.new

    refute config.enabled?
    assert_equal %i[connection_basic resiliency], config.enabled_metric_groups
    assert_empty config.include_commands
    assert_empty config.exclude_commands
    refute config.hide_pubsub_channel_names
    refute config.hide_stream_names
    assert_equal MetricsConfig::DEFAULT_BUCKETS_OPERATION_DURATION, config.buckets_operation_duration
    assert_equal MetricsConfig::DEFAULT_BUCKETS, config.buckets_connection_create_time
    assert_equal MetricsConfig::DEFAULT_BUCKETS, config.buckets_stream_processing_duration
    assert_empty config.custom_attributes
  end

  def test_metrics_config_normalizes_and_freezes
    config = MetricsConfig.new(
      enabled: true,
      enabled_metric_groups: ["command"],
      include_commands: [:get, "set"],
      custom_attributes: { env: "test" }
    )

    assert_equal [:command], config.enabled_metric_groups
    assert_equal %w[GET SET], config.include_commands
    assert_equal({ "env" => "test" }, config.custom_attributes)
    assert config.frozen?
    assert config.custom_attributes.frozen?
    assert config.group_enabled?(:command)
    refute config.group_enabled?(:resiliency)
  end

  def test_group_is_not_enabled_when_metrics_are_disabled
    refute MetricsConfig.new.group_enabled?(:resiliency)
  end

  def test_metrics_config_rejects_unknown_group_and_option
    assert_raises(ArgumentError) { MetricsConfig.new(enabled_metric_groups: [:nope]) }
    assert_raises(ArgumentError) { MetricsConfig.new(nope: true) }
  end

  def test_otel_config_defaults_to_disabled_metrics
    config = OTelConfig.new

    refute config.metrics.enabled?
    assert_nil config.meter_provider
    assert_raises(ArgumentError) { OTelConfig.new(metrics: { enabled: true }) }
  end

  def test_not_enabled_before_init_and_with_metrics_disabled
    refute Redis::Observability.enabled?

    Redis::Observability.init(OTelConfig.new)
    refute Redis::Observability.enabled?
    assert_nil Redis::Observability.force_flush
  end

  def test_init_rejects_anything_but_an_otel_config
    assert_raises(ArgumentError) { Redis::Observability.init(MetricsConfig.new(enabled: true)) }
  end

  def test_init_raises_when_the_metrics_api_is_missing
    Redis::Observability.stubs(:require).with("opentelemetry-metrics-api").raises(LoadError, "cannot load such file")

    error = assert_raises(LoadError) { Redis::Observability.init(enabled_config) }
    assert_match(/opentelemetry-metrics-api.*Ruby 3\.3/, error.message)
    refute Redis::Observability.enabled?
  end

  def test_init_with_disabled_metrics_does_not_load_the_metrics_api
    Redis::Observability.expects(:require).never

    Redis::Observability.init(OTelConfig.new)
  end

  def test_init_records_on_the_given_meter_provider
    provider, exporter = sdk_provider

    Redis::Observability.init(enabled_config(meter_provider: provider))
    assert Redis::Observability.enabled?

    recorder = Redis::Observability.recorder
    recorder.meter.create_counter("redis.test").add(1, attributes: recorder.attributes)
    exporter.pull

    metric = exporter.metric_snapshots.last
    assert_equal "redis.test", metric.name
    assert_equal "redis-rb", metric.instrumentation_scope.name
    assert_equal Redis::VERSION, metric.instrumentation_scope.version
    assert_equal "redis", metric.data_points.first.attributes["db.system.name"]
  end

  def test_init_uses_the_global_meter_provider_by_default
    skip_without_otel
    require "opentelemetry-metrics-api"

    Redis::Observability.init(enabled_config)

    assert_same OpenTelemetry::Internal.meter_provider, Redis::Observability.recorder.meter_provider
  end

  def test_last_init_wins
    provider, = sdk_provider

    Redis::Observability.init(enabled_config(meter_provider: provider))
    Redis::Observability.init(OTelConfig.new)

    refute Redis::Observability.enabled?
  end

  def test_attribute_precedence
    provider, = sdk_provider
    Redis::Observability.init(
      enabled_config(meter_provider: provider, custom_attributes: { "a" => "global", "b" => "global" })
    )

    attributes = Redis::Observability.recorder.attributes(
      { "a" => "builtin", "b" => "builtin", "c" => "builtin" }, { "b" => "client" }
    )

    assert_equal "global", attributes["a"]
    assert_equal "client", attributes["b"]
    assert_equal "builtin", attributes["c"]
    assert_equal "redis-rb:#{Redis::VERSION}", attributes["redis.client.library"]
  end

  def test_shutdown_flushes_then_stops_recording_and_leaves_the_provider_running
    provider, = sdk_provider
    provider.expects(:force_flush).with(timeout: 2)
    provider.expects(:shutdown).never

    Redis::Observability.init(enabled_config(meter_provider: provider))
    Redis::Observability.shutdown(timeout: 2)

    refute Redis::Observability.enabled?
  end

  def test_force_flush_skips_a_provider_that_cannot_flush
    skip_without_otel
    require "opentelemetry-metrics-api"

    Redis::Observability.init(enabled_config(meter_provider: OpenTelemetry::Metrics::MeterProvider.new))

    assert_nil Redis::Observability.force_flush
  end

  private

  def enabled_config(meter_provider: nil, **metrics)
    OTelConfig.new(metrics: MetricsConfig.new(enabled: true, **metrics), meter_provider: meter_provider)
  end

  def skip_without_otel
    skip("the OTel metrics gems need Ruby 3.3") if RUBY_VERSION < "3.3"
  end

  def sdk_provider
    skip_without_otel
    require "opentelemetry-metrics-sdk"

    provider = OpenTelemetry::SDK::Metrics::MeterProvider.new
    exporter = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
    provider.add_metric_reader(exporter)
    [provider, exporter]
  end
end

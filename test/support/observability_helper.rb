# frozen_string_literal: true

require "redis/observability"

# Records on an SDK meter provider with an in-memory exporter, so tests can assert on what would
# be exported. Include after the topology helper, so its teardown runs.
module ObservabilityHelper
  MetricsConfig = Redis::Observability::MetricsConfig
  OTelConfig = Redis::Observability::OTelConfig

  def teardown
    Redis::Observability.shutdown
    super
  end

  private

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

  def enabled_config(meter_provider: nil, **metrics)
    OTelConfig.new(metrics: MetricsConfig.new(enabled: true, **metrics), meter_provider: meter_provider)
  end

  def start_metrics(**metrics)
    provider, @otel_exporter = sdk_provider
    Redis::Observability.init(enabled_config(meter_provider: provider, **metrics))
  end

  def client_config(attributes)
    OTelConfig.new(metrics: MetricsConfig.new(custom_attributes: attributes))
  end

  # Data points of one metric, optionally only those carrying the given attribute values.
  def data_points(name, attributes = {})
    @otel_exporter.reset
    @otel_exporter.pull
    points = @otel_exporter.metric_snapshots.select { |metric| metric.name == name }.flat_map(&:data_points)
    points.select { |point| attributes.all? { |key, value| point.attributes[key] == value } }
  end

  def errors(attributes = {})
    data_points("redis.client.errors", attributes)
  end

  def create_times(attributes = {})
    data_points("db.client.connection.create_time", attributes)
  end

  def durations(attributes = {})
    data_points("db.client.operation.duration", attributes)
  end

  def messages(attributes = {})
    data_points("redis.client.pubsub.messages", attributes)
  end

  def stream_lags(attributes = {})
    data_points("redis.client.stream.lag", attributes)
  end
end

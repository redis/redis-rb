# frozen_string_literal: true

require "redis"

class Redis
  # Native OpenTelemetry metrics. Opt-in: nothing here is loaded by `require "redis"`, and nothing
  # is recorded until {Observability.init} is called with metrics enabled.
  #
  # The design is described in specs/otel/design.md.
  #
  # @example
  #   require "redis/observability"
  #
  #   Redis::Observability.init(
  #     Redis::Observability::OTelConfig.new(
  #       metrics: Redis::Observability::MetricsConfig.new(enabled: true)
  #     )
  #   )
  module Observability
    # Metrics options. Immutable.
    class MetricsConfig
      GROUPS = %i[connection_basic resiliency command pubsub streaming].freeze
      DEFAULT_GROUPS = %i[connection_basic resiliency].freeze

      DEFAULT_BUCKETS_OPERATION_DURATION = [
        0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5
      ].freeze
      DEFAULT_BUCKETS = [0.0001, 0.0005, 0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 5, 10].freeze

      attr_reader :enabled, :enabled_metric_groups, :include_commands, :exclude_commands,
                  :hide_pubsub_channel_names, :hide_stream_names, :buckets_operation_duration,
                  :buckets_connection_create_time, :buckets_stream_processing_duration,
                  :custom_attributes

      alias enabled? enabled

      # @param enabled [Boolean] record metrics
      # @param enabled_metric_groups [Array<Symbol>] any of {GROUPS}
      # @param include_commands [Array<String, Symbol>] when not empty, the only operations recorded
      #   on `db.client.operation.duration`
      # @param exclude_commands [Array<String, Symbol>] operations not recorded on
      #   `db.client.operation.duration`
      # @param hide_pubsub_channel_names [Boolean] leave the channel attribute out
      # @param hide_stream_names [Boolean] leave the stream attribute out
      # @param buckets_operation_duration [Array<Numeric>] boundaries, in seconds
      # @param buckets_connection_create_time [Array<Numeric>] boundaries, in seconds
      # @param buckets_stream_processing_duration [Array<Numeric>] boundaries, in seconds
      # @param custom_attributes [Hash] attributes added to every measurement
      # @raise [ArgumentError] on an unknown metric group
      def initialize(
        enabled: false,
        enabled_metric_groups: DEFAULT_GROUPS,
        include_commands: [],
        exclude_commands: [],
        hide_pubsub_channel_names: false,
        hide_stream_names: false,
        buckets_operation_duration: DEFAULT_BUCKETS_OPERATION_DURATION,
        buckets_connection_create_time: DEFAULT_BUCKETS,
        buckets_stream_processing_duration: DEFAULT_BUCKETS,
        custom_attributes: {}
      )
        @enabled = enabled ? true : false
        @enabled_metric_groups = Array(enabled_metric_groups).map(&:to_sym).freeze
        unknown = @enabled_metric_groups - GROUPS
        unless unknown.empty?
          raise ArgumentError, "unknown metric groups: #{unknown.inspect} (expected any of #{GROUPS.inspect})"
        end

        @include_commands = command_names(include_commands)
        @exclude_commands = command_names(exclude_commands)
        @hide_pubsub_channel_names = hide_pubsub_channel_names ? true : false
        @hide_stream_names = hide_stream_names ? true : false
        @buckets_operation_duration = buckets_operation_duration.dup.freeze
        @buckets_connection_create_time = buckets_connection_create_time.dup.freeze
        @buckets_stream_processing_duration = buckets_stream_processing_duration.dup.freeze
        @custom_attributes = custom_attributes.to_h { |name, value| [name.to_s, value] }.freeze
        freeze
      end

      def group_enabled?(group)
        @enabled && @enabled_metric_groups.include?(group)
      end

      private

      def command_names(names)
        Array(names).map { |name| name.to_s.upcase.freeze }.freeze
      end
    end

    # What is given to {Observability.init}, and to a client as its `otel_config:` option. Immutable.
    class OTelConfig
      attr_reader :metrics, :meter_provider

      # @param metrics [MetricsConfig]
      # @param meter_provider [OpenTelemetry::Metrics::MeterProvider, nil] the provider to record on;
      #   the globally registered one when nil
      def initialize(metrics: MetricsConfig.new, meter_provider: nil)
        raise ArgumentError, "metrics must be a #{MetricsConfig}" unless metrics.is_a?(MetricsConfig)

        @metrics = metrics
        @meter_provider = meter_provider
        freeze
      end
    end

    # The state of one `init`: the configuration and the meter it records on. Replaced as a
    # whole, never mutated, so readers on other threads see either the old or the new one.
    class Recorder
      SHARED_ATTRIBUTES = {
        "db.system.name" => "redis",
        "redis.client.library" => "redis-rb:#{Redis::VERSION}"
      }.freeze

      attr_reader :config, :meter_provider, :meter

      def initialize(config, meter_provider)
        @config = config
        @meter_provider = meter_provider
        @meter = meter_provider.meter("redis-rb", version: Redis::VERSION)
        freeze
      end

      # Later sources win: built-in < the config given to `init` < the client.
      def attributes(builtin = nil, client = nil)
        attributes = SHARED_ATTRIBUTES.dup
        attributes.merge!(builtin) if builtin
        attributes.merge!(@config.custom_attributes)
        attributes.merge!(client) if client
        attributes
      end
    end

    @recorder = nil

    class << self
      # @api private
      attr_reader :recorder

      # Configures observability for every client of the process. The last call wins.
      #
      # @param config [OTelConfig]
      # @raise [LoadError] when metrics are enabled and `opentelemetry-metrics-api` is not installed
      def init(config)
        raise ArgumentError, "expected a #{OTelConfig}, got #{config.inspect}" unless config.is_a?(OTelConfig)

        @recorder = (Recorder.new(config.metrics, resolve_meter_provider(config)) if config.metrics.enabled?)
        nil
      end

      def enabled?
        !@recorder.nil?
      end

      # Asks the meter provider to export what it has collected.
      #
      # @param timeout [Numeric, nil] seconds, passed to the provider unchanged
      def force_flush(timeout: nil)
        provider = @recorder&.meter_provider
        provider.force_flush(timeout: timeout) if provider.respond_to?(:force_flush)
      end

      # Flushes, then stops recording. The meter provider belongs to the application and is left
      # running.
      #
      # @param timeout [Numeric, nil] seconds, passed to the provider unchanged
      def shutdown(timeout: nil)
        force_flush(timeout: timeout)
      ensure
        @recorder = nil
      end

      private

      def resolve_meter_provider(config)
        begin
          require "opentelemetry-metrics-api"
        rescue LoadError => error
          raise LoadError, "Redis::Observability metrics need the opentelemetry-metrics-api gem, " \
                           "which requires Ruby 3.3 or newer (#{error.message})"
        end

        return config.meter_provider if config.meter_provider

        # The global accessor moved between releases of the metrics API.
        if OpenTelemetry::Internal.respond_to?(:meter_provider)
          OpenTelemetry::Internal.meter_provider
        else
          OpenTelemetry.meter_provider
        end
      end
    end
  end
end

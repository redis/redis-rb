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
        "redis.client.library" => "redis-rb:#{Redis::VERSION}".freeze
      }.freeze

      AUTH_CODES = %w[NOAUTH WRONGPASS NOPERM].freeze
      STATUS_CODE = /\A[A-Z][A-Z0-9_]{0,63}\z/
      COMMAND_NAME = /\A[A-Za-z][A-Za-z0-9_.-]{0,63}\z/

      attr_reader :config, :meter_provider, :meter

      def initialize(config, meter_provider)
        @config = config
        @meter_provider = meter_provider
        @meter = meter_provider.meter("redis-rb", version: Redis::VERSION)
        if config.group_enabled?(:resiliency)
          @errors = @meter.create_counter(
            "redis.client.errors",
            unit: "{error}",
            description: "Errors returned to the application or handled inside the client"
          )
        end
        if config.group_enabled?(:connection_basic)
          @create_time = @meter.create_histogram(
            "db.client.connection.create_time",
            unit: "s",
            description: "Time to create a connection, handshake included",
            advisory: { explicit_bucket_boundaries: config.buckets_connection_create_time }
          )
        end
        if config.group_enabled?(:command)
          @duration = @meter.create_histogram(
            "db.client.operation.duration",
            unit: "s",
            description: "Duration of a command, pipeline or transaction, retries included",
            advisory: { explicit_bucket_boundaries: config.buckets_operation_duration }
          )
        end
        if config.group_enabled?(:pubsub)
          @pubsub = @meter.create_counter(
            "redis.client.pubsub.messages",
            unit: "{message}",
            description: "Messages published or received"
          )
        end
        if config.group_enabled?(:streaming)
          @stream_lag = @meter.create_histogram(
            "redis.client.stream.lag",
            unit: "s",
            description: "Age of a stream entry when it is read",
            advisory: { explicit_bucket_boundaries: config.buckets_stream_processing_duration }
          )
        end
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

      # Closes an operation: its retried attempts are internal errors, the error it ended with
      # (when it is one of ours) is the surfaced one.
      def finish(operation, error, client_attributes)
        finished = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        operation.retire unless error
        retries = operation.internal&.size || 0
        # Driver errors too: the cluster transaction adapter raises them untranslated.
        error = nil unless error.is_a?(Redis::BaseError) || error.is_a?(::RedisClient::Error)
        raw, config, peer = operation.pending
        config ||= operation.config
        peer ||= operation.peer

        if @errors
          operation.internal&.each do |internal_error, internal_config, internal_peer|
            count_error(internal_error, nil, internal_config, internal_peer, true, retries, client_attributes)
          end
          # An error already counted came from another client used inside this operation's
          # block, and is only passing through.
          if error && !error.instance_variable_defined?(:@redis_rb_otel_counted)
            count_error(error, raw, config, peer, false, retries, client_attributes)
            error.instance_variable_set(:@redis_rb_otel_counted, true) unless error.frozen?
          end
        end
        return unless @duration

        name = operation_name(operation.name)
        return unless duration_recorded?(name)

        builtin = node_attributes(config, peer)
        builtin["db.operation.name"] = name if name
        builtin["db.namespace"] = (config&.db || 0).to_s
        builtin["redis.client.operation.retry_attempts"] = retries
        error_attributes(builtin, error, raw) if error
        @duration.record(finished - operation.started, attributes: attributes(builtin, client_attributes))
      rescue StandardError
        nil
      end

      # @param direction ["in", "out"]
      def message(direction, channel, sharded, client_attributes)
        return unless @pubsub

        builtin = { "redis.client.pubsub.message.direction" => direction, "redis.client.pubsub.sharded" => sharded }
        builtin["redis.client.pubsub.channel"] = channel.to_s unless @config.hide_pubsub_channel_names
        @pubsub.add(1, attributes: attributes(builtin, client_attributes))
      rescue StandardError
        nil
      end

      # Records how old each entry of an XREAD or XREADGROUP reply is: now minus the millisecond
      # part of its id.
      def stream_entries(streams, group, client_attributes)
        return unless @stream_lag && streams.is_a?(Hash)

        now = Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)
        streams.each do |stream, entries|
          builtin = {}
          builtin["redis.client.stream.name"] = stream.to_s unless @config.hide_stream_names
          builtin["redis.client.stream.consumer_group"] = group.to_s if group
          entry_attributes = attributes(builtin, client_attributes)
          entries.each do |entry|
            milliseconds = entry.first.to_s[/\A\d+/] or next
            lag = (now - milliseconds.to_i) / 1000.0
            @stream_lag.record(lag.negative? ? 0.0 : lag, attributes: entry_attributes)
          end
        end
      rescue StandardError
        nil
      end

      def connection_created(duration, config)
        return unless @create_time

        builtin = node_attributes(config, nil)
        builtin["db.namespace"] = config.db.to_s
        @create_time.record(duration, attributes: attributes(builtin, config.custom[MARKER]))
      rescue StandardError
        nil
      end

      private

      def count_error(error, raw, config, peer, internal, retries, client_attributes)
        builtin = node_attributes(config, peer)
        error_attributes(builtin, error, raw)
        builtin["redis.client.errors.internal"] = internal
        builtin["redis.client.operation.retry_attempts"] = retries
        @errors.add(1, attributes: attributes(builtin, client_attributes))
      end

      def error_attributes(builtin, error, raw)
        code = status_code(raw) || status_code(error)
        builtin["error.type"] = redis_class(error).name
        builtin["redis.client.errors.category"] = category(error, raw, code)
        builtin["db.response.status_code"] = code if code
      end

      # The verb of a command, in upper case. `Redis#call` accepts the command as one nested
      # array, so the verb is the first leaf. Anything that is not a plain command name (it would
      # be arguments, possibly secrets) gives no name at all.
      def operation_name(name)
        name = name.first while name.is_a?(Array)
        name = name.to_s
        name.upcase if COMMAND_NAME.match?(name)
      end

      # `include_commands` wins over `exclude_commands`.
      def duration_recorded?(name)
        included = @config.include_commands
        return included.include?(name) unless included.empty?

        !@config.exclude_commands.include?(name)
      end

      def node_attributes(config, peer)
        attributes = {}
        # An unresolved sentinel config would ask the sentinels for its address.
        return attributes if config.nil? || (config.sentinel? && !config.resolved?)

        if config.path
          attributes["server.address"] = config.path
        else
          attributes["server.address"] = config.host
          attributes["server.port"] = config.port
        end
        if peer
          attributes["network.peer.address"] = peer.ip_address
          attributes["network.peer.port"] = peer.ip_port
        end
        attributes
      end

      # The class the application rescues: driver errors are reported as what they translate to.
      def redis_class(error)
        return error.class if error.is_a?(Redis::BaseError)

        mapping = defined?(Redis::Cluster::Client) ? Redis::Cluster::Client::ERROR_MAPPING : Redis::Client::ERROR_MAPPING
        driver_class = error.class.ancestors.find { |ancestor| mapping.key?(ancestor) }
        driver_class ? mapping[driver_class] : error.class
      end

      # The prefix of the server's error reply, found on the driver error behind `error`.
      def status_code(error)
        4.times do
          return unless error

          code = error.code if error.respond_to?(:code)
          return code if code.is_a?(String) && STATUS_CODE.match?(code)

          error = error.cause
        end
        nil
      end

      def category(error, raw, code)
        return "auth" if AUTH_CODES.include?(code)
        return "server" if code || server_reply?(error)
        return "tls" if tls?(raw) || tls?(error)
        return "network" if redis_class(error) <= Redis::BaseConnectionError

        "other"
      end

      def server_reply?(error)
        error.is_a?(Redis::CommandError) || error.is_a?(::RedisClient::CommandError) ||
          (defined?(Redis::Cluster::CommandErrorCollection) && error.is_a?(Redis::Cluster::CommandErrorCollection))
      end

      def tls?(error)
        return false unless defined?(OpenSSL::SSL::SSLError)

        4.times do
          return false unless error
          return true if error.is_a?(OpenSSL::SSL::SSLError)

          error = error.cause
        end
        false
      end
    end

    # What the attempt hook notes about the operation running on the current fiber.
    class Operation
      attr_reader :owner, :name, :started, :internal, :pending, :config, :peer

      # @param owner [Object] the client the operation runs on
      # @param name [String, Array] the operation name, or the command it is the first word of
      def initialize(owner, name)
        @owner = owner
        @name = name
        @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # A network attempt starts: whatever failed before it was retried.
      def attempt(config, peer)
        retire
        @config = config
        @peer = peer
      end

      def failed(error, config, peer)
        @pending = [error, config, peer]
      end

      def retire
        return unless @pending

        (@internal ||= []) << @pending
        @pending = nil
      end
    end

    # The operation hook, prepended onto Redis: one operation per command, pipeline or transaction.
    module OperationHook
      def pipelined(exception: true, &block)
        Observability.operation(self, "PIPELINE", @options.dig(:custom, MARKER)) { super(exception: exception, &block) }
      end

      def multi(&block)
        Observability.operation(self, "MULTI", @options.dig(:custom, MARKER)) { super(&block) }
      end

      # One operation around the fieldset recovery, so the error it recovers from is internal.
      # Named like the command it sends (`HIMPORT SET`), as any other command is.
      def himport_set(key, fieldset_name, *values)
        Observability.operation(self, "HIMPORT", @options.dig(:custom, MARKER)) { super }
      end

      def publish(channel, message)
        receivers = super
        Observability.recorder&.message("out", channel, false, @options.dig(:custom, MARKER))
        receivers
      end

      def spublish(channel, message)
        receivers = super
        Observability.recorder&.message("out", channel, true, @options.dig(:custom, MARKER))
        receivers
      end

      def xread(*args, **options)
        streams = super
        Observability.recorder&.stream_entries(streams, nil, @options.dig(:custom, MARKER))
        streams
      end

      def xreadgroup(group, *args, **options)
        streams = super
        Observability.recorder&.stream_entries(streams, group, @options.dig(:custom, MARKER))
        streams
      end

      private

      def send_command(command, &block)
        Observability.operation(self, command, @options.dig(:custom, MARKER)) { super(command, &block) }
      end

      def send_blocking_command(command, timeout, &block)
        Observability.operation(self, command, @options.dig(:custom, MARKER)) { super(command, timeout, &block) }
      end

      # Counts each message handed to a `message`, `pmessage` or `smessage` callback, whenever
      # the callback is registered: in the setup block, from another callback, or later.
      def _subscription(method, timeout, channels, block)
        return super unless block

        client_attributes = @options.dig(:custom, MARKER)
        counted = lambda do |subscription|
          subscription.instance_variable_set(:@redis_rb_otel_attributes, client_attributes)
          subscription.extend(CountedSubscription)
          block.call(subscription)
        end
        super(method, timeout, channels, counted)
      end
    end

    # Extends a Redis::Subscription so that the message callbacks it is given count what they
    # receive. The channel is the argument before the payload in all three.
    module CountedSubscription
      def message(&block)
        super(&redis_rb_otel_counted(block, false))
      end

      def pmessage(&block)
        super(&redis_rb_otel_counted(block, false))
      end

      def smessage(&block)
        super(&redis_rb_otel_counted(block, true))
      end

      private

      def redis_rb_otel_counted(callback, sharded)
        return unless callback

        client_attributes = @redis_rb_otel_attributes
        proc do |*event|
          Observability.recorder&.message("in", event[-2], sharded, client_attributes)
          callback.call(*event)
        end
      end
    end

    # A cluster `watch` yields this adapter, whose `multi` never passes through Redis#multi.
    module TransactionAdapterHook
      def multi(&block)
        Observability.operation(@client, "MULTI", @client.config.client_config.dig(:custom, MARKER)) { super(&block) }
      end
    end

    # The attempt hook, a redis-client middleware: one call per network attempt and per connection
    # opened. Only configurations built by redis-rb (they carry MARKER) are measured.
    module Middleware
      def connect(config)
        recorder = Observability.recorder
        return super unless recorder && config.custom.key?(MARKER)

        operation = Thread.current[OPERATION_KEY]
        operation&.retire
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        begin
          connection = super
        rescue ::RedisClient::Error => error
          operation&.failed(error, config, nil)
          raise
        end
        redis_rb_otel_connected(recorder, started, config)
        connection
      end

      def call(command, config)
        operation = Thread.current[OPERATION_KEY]
        return super unless operation && config.custom.key?(MARKER)

        redis_rb_otel_attempt(operation, config) { super }
      end

      def call_pipelined(commands, config)
        if (connecting = @redis_rb_otel_connecting)
          @redis_rb_otel_connecting = nil
          # The first pipeline after `connect` is the handshake, not an attempt.
          return redis_rb_otel_handshake(*connecting, config) { super } if connecting[0].equal?(Observability.recorder)
        end
        operation = Thread.current[OPERATION_KEY]
        return super unless operation && config.custom.key?(MARKER)

        redis_rb_otel_attempt(operation, config) { super }
      end

      private

      def redis_rb_otel_attempt(operation, config)
        operation.attempt(config, redis_rb_otel_peer)
        yield
      rescue ::RedisClient::Error => error
        operation.failed(error, config, @redis_rb_otel_peer)
        raise
      end

      # Read once per connection: the cache is keyed by the connection object, which also covers
      # connections opened while metrics were off.
      def redis_rb_otel_peer
        connection = client.instance_variable_get(:@raw_connection)
        unless connection.equal?(@redis_rb_otel_peer_of)
          @redis_rb_otel_peer_of = connection
          @redis_rb_otel_peer = Observability.peer_address(connection)
        end
        @redis_rb_otel_peer
      end

      def redis_rb_otel_connected(recorder, started, config)
        # A reconnection reuses the connection object.
        @redis_rb_otel_peer_of = nil
        if config.connection_prelude.empty? && !config.id && !config.sentinel?
          recorder.connection_created(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, config)
        else
          @redis_rb_otel_connecting = [recorder, started]
        end
      rescue StandardError
        nil
      end

      def redis_rb_otel_handshake(recorder, started, config)
        operation = Thread.current[OPERATION_KEY]
        begin
          replies = yield
        rescue ::RedisClient::Error => error
          operation&.failed(error, config, @redis_rb_otel_peer)
          raise
        end
        # The driver reads these replies without raising, then raises the first error it does
        # not tolerate (CLIENT SETINFO is unknown to servers older than 7.2).
        begin
          failure = replies.find do |reply|
            reply.is_a?(::RedisClient::CommandError) && !(reply.command[0] == "CLIENT" && reply.command[1] == "SETINFO")
          end
          if failure
            operation&.failed(failure, config, @redis_rb_otel_peer)
          else
            recorder.connection_created(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, config)
          end
        rescue StandardError
          nil
        end
        replies
      end
    end

    # Key of `custom` in the driver configurations redis-rb builds; its value is the client's
    # custom attributes.
    MARKER = :redis_rb_otel
    OPERATION_KEY = :redis_rb_otel_operation

    @recorder = nil
    @hooks_installed = false

    class << self
      # nil in a non-main Ractor, which cannot read it: clients there are not measured.
      #
      # @api private
      def recorder
        @recorder
      rescue Ractor::IsolationError
        nil
      end

      # Configures observability for every client of the process. The last call wins.
      #
      # @param config [OTelConfig]
      # @raise [LoadError] when metrics are enabled and `opentelemetry-metrics-api` is not installed
      def init(config)
        raise ArgumentError, "expected a #{OTelConfig}, got #{config.inspect}" unless config.is_a?(OTelConfig)

        @recorder = (Recorder.new(config.metrics, resolve_meter_provider(config)) if config.metrics.enabled?)
        install_hooks if @recorder
        nil
      end

      # Runs the block as one operation of a client with the given custom attributes.
      #
      # @api private
      def operation(owner, name, client_attributes)
        recorder = self.recorder
        return yield unless recorder

        outer = Thread.current[OPERATION_KEY]
        # Started inside an operation of the same client: part of that operation.
        return yield if outer && outer.owner.equal?(owner)

        operation = Thread.current[OPERATION_KEY] = Operation.new(owner, name)
        begin
          yield
        rescue StandardError => error
          raise
        ensure
          Thread.current[OPERATION_KEY] = outer
          recorder.finish(operation, error, client_attributes)
        end
      end

      # The remote address of a connection's socket. The hiredis driver does not expose it.
      #
      # @api private
      def peer_address(connection)
        return unless connection.is_a?(::RedisClient::RubyConnection)

        address = connection.instance_variable_get(:@io)&.instance_variable_get(:@io)&.to_io&.remote_address
        address if address&.ip?
      rescue StandardError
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

      # Idempotent. Called by the first enabling `init`, and again by the cluster gem when it is
      # loaded after that, for its transaction adapter.
      #
      # @api private
      def install_hooks
        ::RedisClient.register(Middleware)
        ::Redis.prepend(OperationHook)
        ::Redis::Cluster::TransactionAdapter.prepend(TransactionAdapterHook) if defined?(::Redis::Cluster::TransactionAdapter)
        @hooks_installed = true
      end

      # @api private
      def hooks_installed?
        @hooks_installed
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

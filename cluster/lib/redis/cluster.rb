# frozen_string_literal: true

require "redis"

class Redis
  class Cluster < ::Redis
    # Raised when client connected to redis as cluster mode
    # and failed to fetch cluster state information by commands.
    class InitialSetupError < BaseError
    end

    # Raised when client connected to redis as cluster mode
    # and some cluster subcommands were called.
    class OrchestrationCommandNotSupported < BaseError
      def initialize(command, subcommand = '')
        str = [command, subcommand].map(&:to_s).reject(&:empty?).join(' ').upcase
        msg = "#{str} command should be used with care "\
              'only by applications orchestrating Redis Cluster, like redis-trib, '\
              'and the command if used out of the right context can leave the cluster '\
              'in a wrong state or cause data loss.'
        super(msg)
      end
    end

    # Raised when error occurs on any node of cluster.
    class CommandErrorCollection < BaseError
      attr_reader :errors

      # @param errors [Hash{String => Redis::CommandError}]
      # @param error_message [String]
      def initialize(errors, error_message = 'Command errors were replied on any node')
        @errors = errors
        super(error_message)
      end
    end

    # Raised when cluster client can't select node.
    class AmbiguousNodeError < BaseError
    end

    class TransactionConsistencyError < BaseError
    end

    class NodeMightBeDown < BaseError
    end

    # Raised by Redis::Cluster::KeyspaceNotifications#refresh when one or more
    # primaries could not be (re)subscribed.
    class KeyspaceNotificationsRefreshError < BaseError
      attr_reader :errors

      # @param errors [Hash{String => StandardError}] "host:port" => cause
      # @param error_message [String]
      def initialize(errors, error_message = 'Some primaries could not be subscribed for keyspace notifications')
        @errors = errors
        error_message = "#{error_message}: #{errors.keys.join(', ')}" unless errors.empty?
        super(error_message)
      end
    end

    def connection
      raise NotImplementedError, "Redis::Cluster doesn't implement #connection"
    end

    # Create a new client instance
    #
    # @param [Hash] options
    # @option options [Float] :timeout (5.0) timeout in seconds
    # @option options [Float] :connect_timeout (same as timeout) timeout for initial connect in seconds
    # @option options [Symbol] :driver Driver to use, currently supported: `:ruby`, `:hiredis`
    # @option options [Integer, Array<Integer, Float>] :reconnect_attempts Number of attempts trying to connect,
    #   or a list of sleep duration between attempts.
    # @option options [Boolean] :inherit_socket (false) Whether to use socket in forked process or not
    # @option options [Array<String, Hash{Symbol => String, Integer}>] :nodes List of cluster nodes to contact
    # @option options [Boolean] :replica Whether to use readonly replica nodes in Redis Cluster or not
    # @option options [Symbol] :replica_affinity scale reading strategy, currently supported: `:random`, `:latency`
    # @option options [String] :fixed_hostname Specify a FQDN if cluster mode enabled and
    #   client has to connect nodes via single endpoint with SSL/TLS
    # @option options [String, Array<String>, false] :driver_info Identity a library built on top of
    #   `redis-rb` reports to every node via `CLIENT SETINFO`, shown as `lib-name=redis-rb(<driver_info>)`
    #   in `CLIENT LIST`. The recommended format is `<name>_v<version>`; an Array is joined with `;`.
    #   Pass `false` to disable client identification entirely.
    # @option options [Boolean] :himport_auto_prepare (true) Whether to automatically repair a lost
    #   `HIMPORT` fieldset (re-fan out the last prepared schema to all masters and retry the
    #   `himport_set` once) when a node reports it was lost (failover, topology reload, redirection).
    #   When `false`, the error is raised to the caller, who is responsible for retaining the schema
    #   and calling `himport_prepare` again.
    # @option options [Hash] :command_routings Per-command `request_policy`/`response_policy`
    #   overrides passed to the driver, merged on top of redis-rb's own defaults (e.g. `waitaof`)
    #   so caller-supplied entries win.
    #
    # @return [Redis::Cluster] a new client instance
    def initialize(*)
      super
    end
    ruby2_keywords :initialize if respond_to?(:ruby2_keywords, true)

    # Sends `CLUSTER *` command to random node and returns its reply.
    #
    # @see https://redis.io/commands#cluster Reference of cluster command
    #
    # @param subcommand [String, Symbol] the subcommand of cluster command
    #   e.g. `:slots`, `:nodes`, `:slaves`, `:info`, `:'slot-stats'`
    #
    # @return [Object] depends on the subcommand
    #
    # @note `:'slot-stats'` (Redis 8.2) is sent to every primary and the per-node replies are
    #   concatenated, so `LIMIT n` yields up to `n` slots per primary. Each entry is reshaped
    #   into `[slot, { "key-count" => Integer, ... }]`.
    def cluster(subcommand, *args)
      subcommand = subcommand.to_s.downcase
      block = case subcommand
      when 'slots'
        HashifyClusterSlots
      when 'nodes'
        HashifyClusterNodes
      when 'slaves'
        HashifyClusterSlaves
      when 'info'
        HashifyInfo
      when 'slot-stats'
        HashifyClusterSlotStats
      else
        Noop
      end

      send_command([:cluster, subcommand] + args, &block)
    end

    # Watch the given keys to determine execution of the MULTI/EXEC block.
    #
    # Using a block is required for a cluster client. It's different from a standalone client.
    # And you should use the block argument as a receiver if you call commands.
    #
    # An `#unwatch` is automatically issued if an exception is raised within the
    # block that is a subclass of StandardError and is not a ConnectionError.
    #
    # @param keys [String, Array<String>] one or more keys to watch
    # @return [Object] returns the return value of the block
    #
    # @example A typical use case.
    #   # The client is an instance of the internal adapter for the optimistic locking
    #   redis.watch("{my}key") do |client|
    #     if client.get("{my}key") == "some value"
    #       # The tx is an instance of the internal adapter for the transaction
    #       client.multi do |tx|
    #         tx.set("{my}key", "other value")
    #         tx.incr("{my}counter")
    #       end
    #     else
    #       client.unwatch
    #     end
    #   end
    #   #=> ["OK", 6]
    def watch(*keys, &block)
      synchronize { |c| c.watch(*keys, &block) }
    end

    # Forget about all watched keys.
    #
    # In cluster mode #watch requires a block. Calling #unwatch inside that block
    # clears the watched keys on the pinned node. Outside the block there are no
    # watched keys to clear for this client, so it returns `"OK"` without sending
    # a command.
    #
    # @return [String] `"OK"`
    #
    # @see #watch
    def unwatch
      synchronize(&:unwatch)
    end

    # HIMPORT on cluster: redis-cluster-client (>= 0.16.6) routes the whole family natively from
    # the server's command metadata — PREPARE/DISCARD/DISCARDALL fan out to all primaries per
    # their request_policy:all_shards tip (fieldsets are per-connection session state, so every
    # primary's connection needs its own copy), and SET routes by its key's slot via the
    # per-subcommand key spec. HIMPORT defines no response_policy today, so fan-out replies
    # arrive as one-per-primary arrays; these overrides aggregate them for standalone/cluster
    # API parity: PREPARE returns the first "OK" (all-or-raise), the discards return the max
    # across primaries — per-node integers can legitimately diverge when a node joined after
    # the PREPARE. The Array guard keeps the user-facing contract ("OK" / Integer) stable if a
    # future server release adds a response_policy: the driver then aggregates the fan-out
    # itself and hands us a scalar, which we pass through instead of crashing on String#first.
    # Partial fan-out failures raise Redis::Cluster::CommandErrorCollection whose #errors hash
    # tells you which nodes failed; nodes that replied OK keep their fieldsets.
    #
    # The fieldset registry, monitor atomicity and loss-recovery (on "no such fieldset" the
    # last prepared schema is re-fanned out — through these overrides — and the SET retried
    # once) are inherited from the Redis superclass unchanged; `himport_set` needs no override.

    # Build a cluster-aware keyspace-notification manager: it subscribes on **every
    # primary** (notifications are node-local in cluster and never forwarded on the
    # cluster bus — a plain subscribe/psubscribe on a notification channel would
    # silently receive only ~1/N of the events) and dispatches parsed notifications
    # to handlers from a single dispatcher thread. See
    # Redis::Cluster::KeyspaceNotifications for the full semantics.
    #
    # @param error_handler [#call, nil] receives (error, node_key) for every background error
    # @param queue_size [Integer] bound of the shared dispatch queue
    # @return [Redis::Cluster::KeyspaceNotifications]
    def keyspace_notifications(error_handler: nil, queue_size: KeyspaceNotifications::DEFAULT_QUEUE_SIZE)
      KeyspaceNotifications.new(self, base_options: @options, error_handler: error_handler, queue_size: queue_size)
    end

    def himport_prepare(fieldset_name, *fields)
      reply = super
      reply.is_a?(Array) ? reply.first : reply
    end

    def himport_discard(fieldset_name)
      reply = super
      reply.is_a?(Array) ? reply.max : reply
    end

    def himport_discard_all
      reply = super
      reply.is_a?(Array) ? reply.max : reply
    end

    HOTKEYS_NOT_SUPPORTED = 'HOTKEYS commands are not supported in cluster mode: the tracking ' \
                            'session is state of a single node. Connect to that node with ' \
                            'Redis.new(host:, port:) instead.'
    private_constant :HOTKEYS_NOT_SUPPORTED

    def hotkeys_start(**)
      raise NotImplementedError, HOTKEYS_NOT_SUPPORTED
    end

    def hotkeys_get
      raise NotImplementedError, HOTKEYS_NOT_SUPPORTED
    end

    def hotkeys_stop
      raise NotImplementedError, HOTKEYS_NOT_SUPPORTED
    end

    def hotkeys_reset
      raise NotImplementedError, HOTKEYS_NOT_SUPPORTED
    end

    # WAITAOF on cluster: the guarantee is per connection, so the command must reach every
    # primary over the connection that carried this client's writes. The driver leaves it on
    # single-node routing (no aggregation for its `agg_min` tip over array replies), so
    # DEFAULT_COMMAND_ROUTINGS routes it to all shards and the driver returns one
    # `[local, replicas]` pair per primary. Aggregation has to happen here rather than in a
    # reply block on the shared command: the driver applies reply blocks per node, before it
    # collects the fan-out. Each position is collapsed with its minimum, as the server's
    # `response_policy:agg_min` tip prescribes, so the standalone thresholds keep their
    # meaning: `local` is 1 only if every primary fsynced the writes, and `replicas` is the
    # fewest acks any shard got, so `replicas >= numreplicas` holds on every shard. (A sum
    # would let well-replicated shards mask one that is lagging.) Inside `pipelined`/`multi`
    # the driver routes the command to one node and the plain pair comes back, so no
    # aggregation is needed there — but that single node is picked by the driver
    # (`any_replica_node_key`), not by which node carried the pipeline's writes, so the
    # per-connection guarantee is still lost even though the reply shape is correct. The Array
    # guard passes a plain pair through (caller-supplied routing, or a driver that aggregates
    # natively).
    def waitaof(numlocal, numreplicas, timeout)
      reply = super
      reply.first.is_a?(Array) ? reply.transpose.map(&:min) : reply
    end

    private

    # Routing overrides handed to redis-cluster-client for commands whose server tips it does
    # not act on; see #waitaof. Caller-supplied `command_routings` are merged on top and win.
    DEFAULT_COMMAND_ROUTINGS = {
      'waitaof' => { request_policy: 'all_shards' }.freeze
    }.freeze
    private_constant :DEFAULT_COMMAND_ROUTINGS

    def initialize_client(options)
      command_routings = DEFAULT_COMMAND_ROUTINGS.merge((options[:command_routings] || {}).transform_keys(&:to_s))
      # protocol defaults to 3 (RESP3) but a caller-provided protocol: in options overrides it.
      cluster_config = RedisClient.cluster(
        protocol: 3, **options,
        command_routings: command_routings,
        driver_info: ::Redis::LibIdentity.driver_info(options[:driver_info]),
        client_implementation: ::Redis::Cluster::Client
      )
      cluster_config.new_client
    end
  end
end

require "redis/cluster/client"
require "redis/cluster/keyspace_notifications"

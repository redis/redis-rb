# frozen_string_literal: true

require "redis-client"

require "monitor"
require "redis/errors"
require "redis/commands"

class Redis
  BASE_PATH = __dir__.freeze
  Deprecated = Class.new(StandardError)

  class << self
    attr_accessor :silence_deprecations, :raise_deprecations

    def deprecate!(message)
      unless silence_deprecations
        if raise_deprecations
          raise Deprecated, message
        else
          ::Kernel.warn(message)
        end
      end
    end
  end

  # soft-deprecated
  # We added this back for older sidekiq releases
  module Connection
    class << self
      def drivers
        [RedisClient.default_driver]
      end
    end
  end

  include Commands

  SERVER_URL_OPTIONS = %i(url host port path).freeze

  # Create a new client instance
  #
  # @param [Hash] options
  # @option options [String] :url (value of the environment variable REDIS_URL) a Redis URL, for a TCP connection:
  #   `redis://:[password]@[hostname]:[port]/[db]` (password, port and database are optional), for a unix socket
  #    connection: `unix://[path to Redis socket]`. This overrides all other options.
  # @option options [String] :host ("127.0.0.1") server hostname
  # @option options [Integer] :port (6379) server port
  # @option options [String] :path path to server socket (overrides host and port)
  # @option options [Float] :timeout (1.0) timeout in seconds
  # @option options [Float] :connect_timeout (same as timeout) timeout for initial connect in seconds
  # @option options [String] :username Username to authenticate against server
  # @option options [String] :password Password to authenticate against server
  # @option options [Integer] :db (0) Database to select after connect and on reconnects
  # @option options [Symbol] :driver Driver to use, currently supported: `:ruby`, `:hiredis`
  # @option options [Integer] :protocol (3) RESP protocol version to negotiate (`HELLO`). Defaults
  #   to RESP3; set to `2` for RESP2. Servers without RESP3 support automatically fall back to RESP2.
  # @option options [String] :id ID for the client connection, assigns name to current connection by sending
  #   `CLIENT SETNAME`
  # @option options [String, Array<String>, false] :driver_info Identity a library built on top of `redis-rb`
  #   reports to the server via `CLIENT SETINFO`, shown as `lib-name=redis-rb(<driver_info>)` in `CLIENT LIST`.
  #   The recommended format is `<name>_v<version>`; an Array is joined with `;`. Pass `false` to disable
  #   client identification entirely.
  # @option options [Integer, Array<Integer, Float>] :reconnect_attempts Number of attempts trying to connect,
  #   or a list of sleep duration between attempts.
  # @option options [Boolean] :inherit_socket (false) Whether to use socket in forked process or not
  # @option options [Boolean] :himport_auto_prepare (true) Whether to automatically re-prepare a
  #   `HIMPORT` fieldset and retry the `himport_set` once when the server reports the fieldset was
  #   lost (reconnect, failover, `RESET`). When `false`, the error is raised to the caller, who is
  #   responsible for retaining the schema and calling `himport_prepare` again. See the README
  #   "Bulk hash ingestion (HIMPORT)" section.
  # @option options [String] :name The name of the server group to connect to.
  # @option options [Array] :sentinels List of sentinels to contact
  #
  # @return [Redis] a new client instance
  def initialize(options = {})
    @monitor = Monitor.new
    @options = options.dup
    @options[:reconnect_attempts] = 1 unless @options.key?(:reconnect_attempts)
    if ENV["REDIS_URL"] && SERVER_URL_OPTIONS.none? { |o| @options.key?(o) }
      @options[:url] = ENV["REDIS_URL"]
    end
    # Kept as state, not just a local: the RESP3->RESP2 fallback rebuilds @client and must re-apply
    # socket inheritance, otherwise fork safety would be silently lost after a downgrade.
    @inherit_socket = @options.delete(:inherit_socket)
    # HIMPORT fieldsets are server session state that dies with the physical connection; the
    # registry remembers each prepared schema so a lost session can be repaired (see the
    # himport_* overrides below). Deleted from @options so it never reaches RedisClient::Config.
    @himport_auto_prepare = @options.delete(:himport_auto_prepare) != false
    @himport_fieldsets = {}
    @subscription_client = nil

    @client = build_client
    # RedisClient reconnects to the configured database, not the one a SELECT
    # switched to. Keep the active database on the wrapper so #dup and
    # keyspace notifications see the same database as the commands. Cluster
    # clients use a different config object that has no #db; their adapter
    # reports the only database they support.
    configured_db = if @client.respond_to?(:config) && @client.config.respond_to?(:db)
      @client.config.db
    elsif @client.respond_to?(:db)
      @client.db
    end
    @configured_db = configured_db.is_a?(Integer) ? configured_db : 0
    @selected_db = @configured_db
    @selected_db_generation = 0
    @selected_db_connection = physical_connection
    @raw_transaction = nil
  end

  # Run code without the client reconnecting
  def without_reconnect(&block)
    # Route through #synchronize like every other @client access: it holds @monitor and applies the
    # RESP3->RESP2 fallback. disable_reconnection establishes the connection eagerly, so if that
    # handshake fails the fallback rebuilds @client and the whole block re-runs against the new
    # (RESP2) client — keeping disable_reconnection bound to the live @client rather than a discarded
    # one. Referencing the block argument (not @client) is what makes the retry pick up the rebuild.
    synchronize do |client|
      client.disable_reconnection(&block)
    end
  end

  # Test whether or not the client is connected
  def connected?
    @client.connected? || @subscription_client&.connected?
  end

  # Disconnect the client as quickly and silently as possible.
  def close
    @client.close
    @subscription_client&.close
    @raw_transaction = nil
  end
  alias disconnect! close

  def with
    yield self
  end

  def _client
    @client
  end

  def pipelined(exception: true)
    synchronize do |client|
      connection = nil
      generation_before = @selected_db_generation
      result = begin
        # Collect results even when exception is true so all replies are applied to
        # their futures and database tracking before the first error is raised.
        raw_result = client.pipelined(exception: false) do |raw_pipeline|
          connection = PipelinedConnection.new(
            raw_pipeline,
            client: client,
            exception: exception,
            connection_proc: -> { physical_connection(client) },
            raw_transaction_reader: -> { @raw_transaction },
            raw_transaction_writer: ->(transaction) { @raw_transaction = transaction },
            defer_replies: true
          )
          yield connection
          generation_before = @selected_db_generation
        end
        # Apply the completed batch selection before reply converters run, so
        # reentrant duplication and notifications see the socket's database.
        reset_selected_db_if_reconnected(client)
        remember_selected_db(connection, client, generation_before)
        connection ? connection.finish_replies : raw_result
      ensure
        reset_selected_db_if_reconnected(client)
        remember_selected_db(connection, client, generation_before)
      end
      raise connection.error if connection&.error

      result
    end
  rescue ::RedisClient::Error => error
    # With sentinels, @client is a plain RedisClient that doesn't translate its own errors.
    Client.translate_error!(error)
  end

  # Keep the connection so a SELECT queued in the transaction reaches #selected_db
  # before the monitor is released, including when one command in it fails.
  def multi
    connection = nil
    raw_results = nil
    selections_settled = false
    generation_before = @selected_db_generation
    settle_selections = lambda do |results|
      next unless connection && results.is_a?(::Array) && !cluster_client?

      connection.settle_selections_from_results(results)
      db = connection.db
      record_selected_db(db) unless db.nil?
    end
    synchronize do |client|
      client.multi do |raw_transaction|
        unless cluster_client? || !raw_transaction.respond_to?(:_coerce!)
          original_coerce = raw_transaction.method(:_coerce!)
          raw_transaction.define_singleton_method(:_coerce!) do |results|
            raw_results = results
            unless selections_settled
              settle_selections.call(results)
              selections_settled = true
            end
            original_coerce.call(results)
          end
        end
        connection = MultiConnection.new(
          raw_transaction,
          client: client,
          connection_proc: -> { physical_connection(client) }
        )
        yield connection
        generation_before = @selected_db_generation
      end
    rescue StandardError => error
      if connection && (error.is_a?(::RedisClient::CommandError) || error.is_a?(Redis::CommandError))
        connection.apply_immediate_db_selection
        db = connection.db
        record_selected_db(db) unless db.nil?
      end
      raise
    ensure
      if connection && !selections_settled && @selected_db_generation == generation_before
        settle_selections.call(raw_results)
      end
      reset_selected_db_if_reconnected(client)
    end
  rescue ::RedisClient::Error => error
    Client.translate_error!(error)
  end

  def id
    @client.id || @client.server_url
  end

  def inspect
    "#<Redis client v#{Redis::VERSION} for #{id}>"
  end

  def dup(**option_overrides)
    # inherit_socket and himport_auto_prepare are stripped from @options before the client config
    # is built (RedisClient::Config doesn't know them); merge the live values back so the
    # duplicate keeps the caller's settings instead of silently reverting to defaults.
    # Explicit overrides win — keyspace_notifications relies on this to disable transport
    # retries on the connection its manager owns.
    options = @options.merge(inherit_socket: @inherit_socket,
                             himport_auto_prepare: @himport_auto_prepare,
                             **option_overrides)
    # A cluster config has no database option; adding one makes its constructor
    # reject the duplicate. Standalone clients need the duplicated client to keep
    # the active selection instead of the startup one, unless the overrides pick
    # the database directly or through a replacement URL.
    unless @options.key?(:nodes) || option_overrides.key?(:db) || option_overrides.key?(:url)
      options[:db] = selected_db
    end
    self.class.new(options)
  end

  def connection
    {
      host: @client.host,
      port: @client.port,
      db: selected_db,
      id: id,
      location: "#{@client.host}:#{@client.port}"
    }
  end

  # The database this client's commands currently use. After the transport
  # closes or replaces its physical connection, the next command starts on the
  # configured database, so report that instead of a SELECT on the old socket.
  #
  # @return [Integer]
  def selected_db
    return @configured_db if cluster_client?
    return @configured_db unless @client.connected?
    return @selected_db if @selected_db == @configured_db

    @selected_db_connection.equal?(physical_connection) ? @selected_db : @configured_db
  end

  # HIMPORT overrides adding fieldset-loss recovery on top of the transport-pure methods in
  # Commands::Hashes. The connection can be transparently replaced under the caller (reconnect
  # after a network error, failover, RESET by a proxy), destroying every prepared fieldset. The
  # server then answers HIMPORT SET with "no such fieldset" — the authoritative signal that the
  # session was lost. These overrides remember the last schema prepared per fieldset name and,
  # on that error, re-prepare it and retry the SET exactly once. An explicitly discarded
  # fieldset is removed from the registry and is never resurrected. Disable the recovery with
  # `Redis.new(himport_auto_prepare: false)`: the loss error then propagates, and re-preparing is
  # the caller's responsibility — the registry is internal state with no public reader, so callers
  # must retain their schemas themselves.

  # Each method holds @monitor across the server command AND its registry mutation: the two must
  # be atomic with respect to other threads, otherwise a himport_set failing between another
  # thread's DISCARD reply and its registry delete would still see the schema and re-prepare,
  # resurrecting the fieldset the discard just removed. @monitor is reentrant, so the nested
  # send_command/himport_prepare calls re-enter it safely.

  def himport_prepare(fieldset_name, *fields)
    fields.flatten!(1)
    fields.map! { |field| field.dup.freeze }
    @monitor.synchronize do
      reply = super(fieldset_name, fields)
      @himport_fieldsets[fieldset_name.to_s] = fields.freeze
      reply
    end
  end

  def himport_set(key, fieldset_name, *values)
    @monitor.synchronize do
      super
    rescue CommandError => error
      fields = @himport_fieldsets[fieldset_name.to_s]
      raise unless @himport_auto_prepare && fields && error.message.include?("no such fieldset")

      himport_prepare(fieldset_name, fields)
      # `super` (not himport_set) so a second failure propagates instead of recovering again.
      super
    end
  end

  def himport_discard(fieldset_name)
    @monitor.synchronize do
      reply = super
      @himport_fieldsets.delete(fieldset_name.to_s)
      reply
    end
  end

  def himport_discard_all
    @monitor.synchronize do
      reply = super
      @himport_fieldsets.clear
      reply
    end
  end

  private

  # Builds @client from @options and applies any instance-level settings (socket inheritance) that
  # live outside @options. Used both at construction and when the RESP3->RESP2 fallback rebuilds the
  # client, so those settings survive a protocol downgrade.
  def build_client
    client = initialize_client(@options)
    client.inherit_socket! if @inherit_socket
    client
  end

  def initialize_client(options)
    if options.key?(:cluster)
      raise "Redis Cluster support was moved to the `redis-clustering` gem."
    end

    if options.key?(:sentinels)
      Client.sentinel(**options).new_client
    else
      Client.config(**options).new_client
    end
  end

  # All access to @client funnels through here: it serializes on @monitor and applies the RESP3
  # protocol fallback. Routing pipelined/multi/watch (which all call synchronize) through the same
  # path means they fall back to RESP2 against pre-HELLO servers just like single commands do.
  def synchronize
    @monitor.synchronize do
      reset_selected_db_if_reconnected
      with_protocol_fallback do
        yield(@client)
      end
    end
  end

  def cluster_client?
    @options.key?(:nodes)
  end

  # The socket object owned by redis-client. It is replaced when the transport
  # reconnects, so identity tells us whether a SELECT outlived its connection.
  def physical_connection(client = @client)
    return if cluster_client?
    return unless client.instance_variable_defined?(:@raw_connection)

    client.instance_variable_get(:@raw_connection)
  end

  # A reconnect returns to the configured database, so a SELECT made on an
  # earlier socket must not outlive it. Also called after every command and batch
  # so a transparent reconnect within a call resets the tracker while the
  # monitor is still held.
  def reset_selected_db_if_reconnected(client = @client)
    return if cluster_client? || @selected_db == @configured_db

    connected = client.respond_to?(:connected?) && client.connected?
    current = physical_connection(client)
    return if connected && @selected_db_connection.equal?(current)

    @selected_db = @configured_db
    @selected_db_connection = current
  rescue ::RedisClient::Error
    @selected_db = @configured_db
    @selected_db_connection = physical_connection(client)
  end

  # A SELECT or RESET changes the database on the connection, including raw
  # `call("SELECT", n)`, symbol command names, and `RESET` returning to DB 0.
  # Raw MULTI commands only queue SELECT/RESET; apply them when EXEC runs and
  # drop them on DISCARD.
  def track_database_selection(command, reply)
    return if cluster_client? || !command.is_a?(Array)

    name = command.first.to_s
    if command.size == 1
      if name.casecmp?("multi")
        if reply == "OK"
          @raw_transaction = { connection: physical_connection, position: 0, selections: [] }
        end
        return
      elsif name.casecmp?("discard")
        @raw_transaction = nil
        return
      elsif name.casecmp?("exec")
        transaction = active_raw_transaction
        @raw_transaction = nil
        apply_raw_transaction_selections(transaction, reply)
        return
      elsif name.casecmp?("reset") && reply == "RESET"
        @raw_transaction = nil
        record_selected_db(0)
        return
      end
    end

    if (transaction = active_raw_transaction) && reply == "QUEUED"
      position = transaction[:position]
      transaction[:position] += 1
      if command.size == 2 && name.casecmp?("select")
        transaction[:selections] << [position, :select, snapshot_db_arg(command[1])]
      elsif command.size == 1 && name.casecmp?("reset")
        transaction[:selections] << [position, :reset, 0]
      end
      return
    end

    return unless reply == "OK" && command.size == 2 && name.casecmp?("select")

    @raw_transaction = nil
    record_selected_db(command[1])
  rescue ArgumentError, TypeError
    nil
  end

  def snapshot_db_arg(db)
    db.is_a?(String) ? db.dup : db
  end

  def active_raw_transaction
    transaction = @raw_transaction
    return unless transaction

    connected = @client.respond_to?(:connected?) && @client.connected?
    return transaction if connected && transaction[:connection].equal?(physical_connection)

    @raw_transaction = nil
  rescue ::RedisClient::Error
    @raw_transaction = nil
  end

  def apply_raw_transaction_selections(transaction, reply)
    return unless transaction && reply.is_a?(Array)

    transaction[:selections].reverse_each do |position, kind, value|
      next if position >= reply.size
      next unless reply[position] == (kind == :reset ? "RESET" : "OK")

      record_selected_db(kind == :reset ? 0 : value)
      break
    end
  end

  def record_selected_db(db)
    @selected_db = Integer(db)
    @selected_db_connection = physical_connection
    @selected_db_generation += 1
  rescue ArgumentError, TypeError
    nil
  end

  # A pipeline or transaction can queue SELECT or RESET. Apply the last successful
  # one after the whole batch returns, unless a reentrant reply converter changed
  # the database later. The connection captured with that selection must still be
  # the active one; a reconnect returns to the configured database.
  def remember_selected_db(connection, client, generation)
    return if cluster_client? || !connection || @selected_db_generation != generation

    selection = connection.db_selection
    return unless selection

    connected = client.respond_to?(:connected?) && client.connected?
    current = physical_connection(client)
    return unless connected && selection.connection.equal?(current)

    record_selected_db(selection.value)
  end

  def send_command(command, &block)
    synchronize do |client|
      if cluster_client?
        client.call_v(command, &block)
      else
        reply = begin
          client.call_v(command)
        rescue StandardError
          track_database_selection(command, nil)
          raise
        end
        reset_selected_db_if_reconnected(client)
        track_database_selection(command, reply)
        block ? block.call(reply) : reply
      end
    end
  rescue ::RedisClient::Error => error
    Client.translate_error!(error)
  end

  def send_blocking_command(command, timeout, &block)
    synchronize do |client|
      if cluster_client?
        client.blocking_call_v(timeout, command, &block)
      else
        reply = begin
          client.blocking_call_v(timeout, command)
        rescue StandardError
          track_database_selection(command, nil)
          raise
        end
        reset_selected_db_if_reconnected(client)
        track_database_selection(command, reply)
        block ? block.call(reply) : reply
      end
    end
  rescue ::RedisClient::Error => error
    Client.translate_error!(error)
  end

  # We default to RESP3. Servers that don't support it reject the `HELLO 3` handshake (most
  # notably Redis < 6.0, which has no HELLO command). Rebuild the client as RESP2 once so those
  # servers keep working without the user setting `protocol: 2`.
  #
  # This is the single fallback point for every client type. Each one surfaces the resp3-unsupported
  # error here untranslated (still a RedisClient::Error): standalone/distributed via
  # Redis::Client#call_v et al., sentinel via the plain RedisClient (which never translates), and
  # cluster via Redis::Cluster::Client#handle_errors. Because every @client access — single commands,
  # pipelined, multi, watch, and the pub/sub socket — flows through #synchronize, wrapping it here
  # covers them all.
  #
  # Must be called while holding @monitor: it closes and replaces @client, so it has to be
  # serialized with the command execution that uses @client. The retried block re-reads @client, so
  # callers must reference the rebuilt instance (via the synchronize block argument), not a cached
  # one.
  def with_protocol_fallback
    yield
  rescue ::RedisClient::Error => error
    if @options.fetch(:protocol, 3).to_i == 3 && Client.resp3_unsupported?(error)
      @options = @options.merge(protocol: 2)
      @client.close
      @client = build_client
      # Warn only once the RESP2 client is actually in place — if the rebuild itself raises we
      # haven't really fallen back. Fires once per client: @options[:protocol] is now 2, so this
      # branch never re-enters. Passing `protocol: 2` explicitly skips it (and silences this).
      warn("Redis: the server does not support RESP3 (the HELLO 3 handshake failed); falling back " \
           "to RESP2. Pass `protocol: 2` to select RESP2 explicitly and silence this warning.")
      retry
    end

    raise
  end

  def _subscription(method, timeout, channels, block)
    if block
      if @subscription_client
        raise SubscriptionError, "This client is already subscribed"
      end

      begin
        # The pub/sub second socket is opened via @client.pubsub, which connects through
        # ensure_connected rather than a command path. Route it through #synchronize so the same
        # RESP3->RESP2 fallback applies when subscribe is the first operation against an old server.
        @subscription_client = SubscribedClient.new(synchronize(&:pubsub))
        if timeout > 0
          @subscription_client.send(method, timeout, *channels, &block)
        else
          @subscription_client.send(method, *channels, &block)
        end
      ensure
        @subscription_client&.close
        @subscription_client = nil
      end
    else
      # Capture before use: the subscribed thread's teardown nils the ivar
      # concurrently, and reading it twice would turn that race into a
      # NoMethodError on nil instead of the SubscriptionError callers handle.
      client = @subscription_client
      unless client
        raise SubscriptionError, "This client is not subscribed"
      end

      client.call_v([method].concat(channels))
    end
  end
end

require "redis/version"
require "redis/lib_identity"
require "redis/client"
require "redis/pipeline"
require "redis/subscribe"
require "redis/keyspace_notifications"
require "redis/xxh3"

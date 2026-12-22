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
    @selected_db = configured_database
    @remembered_auth = false
    @queued_transaction_commands = nil
    @queued_transaction_count = 0
    @tracked_connection = nil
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
  end
  alias disconnect! close

  def with
    yield self
  end

  def _client
    @client
  end

  def pipelined(exception: true)
    client = nil
    synchronize do |current_client|
      client = current_client
      connection = nil
      raw_results = current_client.pipelined(exception: false) do |raw_pipeline|
        connection = PipelinedConnection.new(
          raw_pipeline,
          client: current_client,
          exception: exception,
          tracker: ->(command, reply) { track_command(command, reply) },
          deferred: true
        )
        yield connection
      end
      connection&.apply_tracked_state(raw_results)
      if exception && (error = raw_results.find { |result| result.is_a?(::RedisClient::Error) })
        translate_redis_error!(current_client, error)
      end
      connection ? connection.coerce_results(raw_results) : raw_results
    end
  rescue ::RedisClient::Error => error
    # With sentinels, @client is a plain RedisClient that doesn't translate its own errors.
    translate_redis_error!(client, error)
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
    self.class.new(@options.merge(inherit_socket: @inherit_socket,
                                  himport_auto_prepare: @himport_auto_prepare,
                                  **option_overrides))
  end

  def connection
    {
      host: @client.host,
      port: @client.port,
      db: @client.db,
      id: id,
      location: "#{@client.host}:#{@client.port}"
    }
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
      with_protocol_fallback do
        yield(@client)
      end
    end
  end

  def send_command(command, &block)
    synchronize do |client|
      raw_reply = nil
      result = client.call_v(command) do |reply|
        raw_reply = reply
        block ? block.call(reply) : reply
      end
      track_command(command, raw_reply)
      result
    end
  rescue ::RedisClient::Error => error
    clear_raw_transaction_state(command)
    Client.translate_error!(error)
  end

  def configured_database
    config = @client.config if @client.respond_to?(:config)
    Integer(config.respond_to?(:db) ? config.db : 0)
  rescue ArgumentError, TypeError
    0
  end

  def translate_redis_error!(client, error)
    raise error if Client.resp3_unsupported?(error)

    if client && defined?(::Redis::Cluster::Client) && client.is_a?(::Redis::Cluster::Client)
      ::Redis::Cluster::Client.translate_error!(error)
    else
      Client.translate_error!(error)
    end
  end

  def refresh_connection_state
    return unless @client.instance_variable_defined?(:@raw_connection)

    connection = @client.instance_variable_get(:@raw_connection)
    return if connection.equal?(@tracked_connection)

    @tracked_connection = connection
    @selected_db = configured_database
    @queued_transaction_commands = nil
    @queued_transaction_count = 0
  end

  def clear_raw_transaction_state(command)
    return unless %w[multi exec discard].include?(command_name(command))

    @queued_transaction_commands = nil
    @queued_transaction_count = 0
  end

  def track_command(command, reply)
    refresh_connection_state
    track_raw_transaction(command, reply)
    return unless reply == "OK"

    track_database_selection(command)
    remember_auth(command)
  end

  def track_raw_transaction(command, reply)
    case command_name(command)
    when "multi"
      if reply == "OK"
        @queued_transaction_commands = []
        @queued_transaction_count = 0
      end
    when "discard"
      @queued_transaction_commands = nil
    when "exec"
      if reply.is_a?(Array) && @queued_transaction_commands
        @queued_transaction_commands.each do |index, queued_command|
          track_command(queued_command, reply[index]) if reply[index] == "OK"
        end
      end
      @queued_transaction_commands = nil
    else
      if reply == "QUEUED" && @queued_transaction_commands
        if state_command?(command)
          @queued_transaction_commands << [@queued_transaction_count, command]
        end
        @queued_transaction_count += 1
      end
    end
  end

  def command_name(command)
    return unless command.is_a?(Array)

    name = command[0]
    name.to_s.downcase if name.is_a?(Symbol) || name.is_a?(String)
  end

  def state_command?(command)
    name = command_name(command)
    name == "auth" || name == "select"
  end

  def track_database_selection(command)
    return unless command.is_a?(Array) && command.size == 2

    name = command[0]
    return unless name == :select || (name.is_a?(String) && name.casecmp?("select"))

    @selected_db = Integer(command[1])
    if @remembered_auth
      @options[:db] = @selected_db
      Client.update_config_db!(@client.config, @selected_db)
    end
  rescue ArgumentError, TypeError
    nil
  end

  # AUTH changes the credentials of the current socket only. Remember them so a
  # reconnect or fork authenticates with the same user instead of the startup
  # options, which may have no credentials or the default user. Update the
  # existing config instead of replacing the client, so the live socket keeps
  # its selected database, WATCH, and transaction state.
  def remember_auth(command)
    return unless command.is_a?(Array) && (command.size == 2 || command.size == 3)

    name = command[0]
    return unless name == :auth || (name.is_a?(String) && name.casecmp?("auth"))

    username, password = command.size == 3 ? [command[1], command[2]] : [nil, command[1]]
    username = username&.to_s
    config = @client.config if @client.respond_to?(:config)
    if username.nil? && config.respond_to?(:username) && config.username != "default"
      # A password-only AUTH logs in as the default user. Make that explicit so
      # rebuilding from URL options cannot restore the URL's old username.
      username = "default"
    end
    password = password.to_s
    db = @options.key?(:nodes) ? nil : @selected_db
    @options = @options.merge(username: username, password: password)
    @options[:db] = db if db
    @remembered_auth = Client.update_config_auth!(@client.config, username, password, db)
    return if @remembered_auth

    # Configs without mutable auth fields, such as cluster, keep the rebuild path.
    @client.close
    @client = build_client
    @tracked_connection = nil
  end

  def send_blocking_command(command, timeout, &block)
    synchronize do |client|
      raw_reply = nil
      result = client.blocking_call_v(timeout, command) do |reply|
        raw_reply = reply
        block ? block.call(reply) : reply
      end
      track_command(command, raw_reply)
      result
    end
  rescue ::RedisClient::Error => error
    clear_raw_transaction_state(command)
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

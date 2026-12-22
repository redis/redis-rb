# frozen_string_literal: true

class Redis
  module Commands
    module Transactions
      # Mark the start of a transaction block.
      #
      # @example With a block
      #   redis.multi do |multi|
      #     multi.set("key", "value")
      #     multi.incr("counter")
      #   end # => ["OK", 6]
      #
      # @yield [multi] the commands that are called inside this block are cached
      #   and written to the server upon returning from it
      # @yieldparam [Redis] multi `self`
      #
      # @return [Array<...>]
      #   - an array with replies
      #
      # @see #watch
      # @see #unwatch
      def multi(&block)
        client = nil
        synchronize do |current_client|
          client = current_client
          if cluster_client?(current_client)
            multi_with_driver(current_client, &block)
          else
            multi_with_deferred_pipeline(current_client, &block)
          end
        end
      rescue ::RedisClient::Error => error
        # With sentinels, the client is a plain RedisClient that doesn't translate its own errors.
        translate_redis_error!(client, error)
      end

      # Watch the given keys to determine execution of the MULTI/EXEC block.
      #
      # Using a block is optional, but is necessary for thread-safety.
      #
      # An `#unwatch` is automatically issued if an exception is raised within the
      # block that is a subclass of StandardError and is not a ConnectionError.
      #
      # @example With a block
      #   redis.watch("key") do
      #     if redis.get("key") == "some value"
      #       redis.multi do |multi|
      #         multi.set("key", "other value")
      #         multi.incr("counter")
      #       end
      #     else
      #       redis.unwatch
      #     end
      #   end
      #     # => ["OK", 6]
      #
      # @example Without a block
      #   redis.watch("key")
      #     # => "OK"
      #
      # @param [String, Array<String>] keys one or more keys to watch
      # @return [Object] if using a block, returns the return value of the block
      # @return [String] if not using a block, returns `OK`
      #
      # @see #unwatch
      # @see #multi
      def watch(*keys)
        synchronize do |client|
          res = client.call_v([:watch] + keys)

          if block_given?
            begin
              yield(self)
            rescue ConnectionError
              raise
            rescue StandardError
              unwatch
              raise
            end
          else
            res
          end
        end
      rescue ::RedisClient::Error => error
        Client.translate_error!(error)
      end

      # Forget about all watched keys.
      #
      # @return [String] `OK`
      #
      # @see #watch
      # @see #multi
      def unwatch
        send_command([:unwatch])
      end

      # Execute all commands issued after MULTI.
      #
      # Only call this method when `#multi` was called **without** a block.
      #
      # @return [nil, Array<...>]
      #   - when commands were not executed, `nil`
      #   - when commands were executed, an array with their replies
      #
      # @see #multi
      # @see #discard
      def exec
        send_command([:exec])
      end

      # Discard all commands issued after MULTI.
      #
      # @return [String] `"OK"`
      #
      # @see #multi
      # @see #exec
      def discard
        send_command([:discard])
      end

      private

      def multi_with_driver(current_client)
        connection = nil
        begin
          current_client.multi do |raw_transaction|
            connection = MultiConnection.new(
              raw_transaction,
              client: current_client,
              tracker: ->(command, reply) { track_command(command, reply) }
            )
            yield connection
          end
        ensure
          connection&.apply_tracked_state
        end
      end

      def multi_with_deferred_pipeline(current_client)
        recorder = MultiCommandRecorder.new
        futures = []
        connection = MultiConnection.new(recorder, futures, client: current_client, deferred: true)
        yield connection

        if futures.empty?
          []
        else
          raw_results = current_client.pipelined(exception: false) do |raw_pipeline|
            raw_pipeline.call_v([:multi])
            recorder.commands.each { |command| raw_pipeline.call_v(command) }
            raw_pipeline.call_v([:exec])
          end
          track_command([:multi], raw_results[0])
          futures.each_with_index do |future, index|
            track_command(future._command, raw_results[index + 1])
          end
          exec_reply = raw_results.last
          track_command([:exec], exec_reply)
          if (error = raw_results.find { |result| result.is_a?(::RedisClient::Error) })
            raise error
          end

          resolve_transaction_results(futures, exec_reply)
        end
      end

      def resolve_transaction_results(futures, replies)
        raise replies if replies.is_a?(::StandardError)
        return replies unless replies.is_a?(Array)

        replies.each_with_index do |reply, index|
          future = futures[index]
          if reply.is_a?(::RedisClient::Error)
            reply._set_command(future._command) if future && reply.respond_to?(:_set_command)
            raise reply
          end
          replies[index] = future._set(reply) if future
        end
        replies
      end
    end
  end
end

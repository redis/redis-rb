# frozen_string_literal: true

require 'delegate'
require 'redis-cluster-client'
require 'redis/cluster/transaction_adapter'

class Redis
  class Cluster
    class Client < RedisClient::Cluster
      ERROR_MAPPING = ::Redis::Client::ERROR_MAPPING.merge(
        RedisClient::Cluster::InitialSetupError => Redis::Cluster::InitialSetupError,
        RedisClient::Cluster::OrchestrationCommandNotSupported => Redis::Cluster::OrchestrationCommandNotSupported,
        RedisClient::Cluster::AmbiguousNodeError => Redis::Cluster::AmbiguousNodeError,
        RedisClient::Cluster::ErrorCollection => Redis::Cluster::CommandErrorCollection,
        RedisClient::Cluster::Transaction::ConsistencyError => Redis::Cluster::TransactionConsistencyError,
        RedisClient::Cluster::NodeMightBeDown => Redis::Cluster::NodeMightBeDown,
      )

      class << self
        def config(protocol: 3, **kwargs)
          super(protocol: protocol, **kwargs)
        end

        def sentinel(protocol: 3, **kwargs)
          super(protocol: protocol, **kwargs)
        end

        def translate_error!(error, mapping: ERROR_MAPPING)
          case error
          when RedisClient::Cluster::ErrorCollection
            error.errors.each_value do |node_error|
              if node_error.is_a?(RedisClient::AuthenticationError)
                raise mapping.fetch(node_error.class), node_error.message, node_error.backtrace
              end
            end

            remapped_node_errors = error.errors.map do |node_key, node_error|
              remapped = mapping.fetch(node_error.class, node_error.class).new(node_error.message)
              remapped.set_backtrace node_error.backtrace
              [node_key, remapped]
            end.to_h

            raise(Redis::Cluster::CommandErrorCollection.new(remapped_node_errors, error.message).tap do |remapped|
              remapped.set_backtrace error.backtrace
            end)
          else
            Redis::Client.translate_error!(error, mapping: mapping)
          end
        end
      end

      def initialize(*)
        handle_errors { super }
      end
      ruby2_keywords :initialize if respond_to?(:ruby2_keywords, true)

      def id
        server_url.join(' ')
      end

      def server_url
        @router.nil? ? @config.startup_nodes.keys : router.node_keys
      end

      def connected?
        true
      end

      def disable_reconnection
        yield # TODO: do we need this, is it doable?
      end

      def timeout
        config.read_timeout
      end

      def db
        0
      end

      undef_method :call
      undef_method :call_once
      undef_method :call_once_v
      undef_method :blocking_call

      def call_v(command, &block)
        handle_errors { super(command, &block) }
      end

      def blocking_call_v(timeout, command, &block)
        timeout += self.timeout if timeout && timeout > 0
        handle_errors { super(timeout, command, &block) }
      end

      # Inside a pipeline or transaction the driver routes the keyless HOTKEYS verbs to an
      # arbitrary node, so they are rejected there just as Redis::Cluster rejects direct calls.
      class HotkeysGuard < SimpleDelegator
        def call_v(command, &block)
          reject_hotkeys(command)
          super
        end

        def blocking_call_v(timeout, command, &block)
          reject_hotkeys(command)
          super
        end

        private

        def reject_hotkeys(command)
          raise NotImplementedError, HOTKEYS_NOT_SUPPORTED if command.first.to_s.casecmp?('hotkeys')
        end
      end
      private_constant :HotkeysGuard

      def pipelined(exception: true)
        handle_errors { super(exception: exception) { |pipeline| yield HotkeysGuard.new(pipeline) } }
      end

      def multi(watch: nil)
        handle_errors { super(watch: watch) { |transaction| yield HotkeysGuard.new(transaction) } }
      end

      def watch(*keys, &block)
        unless block_given?
          raise(
            Redis::Cluster::TransactionConsistencyError,
            'A block is required if you use the cluster client.'
          )
        end

        unless block.arity == 1
          raise(
            Redis::Cluster::TransactionConsistencyError,
            'Given block needs an argument if you use the cluster client.'
          )
        end

        handle_errors do
          RedisClient::Cluster::OptimisticLocking.new(router).watch(keys) do |c, slot, asking|
            transaction = Redis::Cluster::TransactionAdapter.new(
              self, router, @command_builder, node: c, slot: slot, asking: asking
            )

            previous_transaction = @active_transaction
            @active_transaction = transaction
            begin
              result = yield transaction
              c.call('UNWATCH') unless transaction.lock_released?
              result
            ensure
              @active_transaction = previous_transaction
            end
          end
        end
      end

      def unwatch
        handle_errors do
          if @active_transaction
            @active_transaction.unwatch
          else
            'OK'
          end
        end
      end

      private

      def handle_errors
        yield
      rescue ::RedisClient::Error => error
        # Let RESP3-unsupported errors (e.g. a node without HELLO) propagate untranslated so
        # Redis#send_command can transparently fall back to RESP2.
        raise if Redis::Client.resp3_unsupported?(error)

        Redis::Cluster::Client.translate_error!(error)
      end
    end
  end
end

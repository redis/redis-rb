# frozen_string_literal: true

require "delegate"

class Redis
  class PipelinedConnection
    attr_accessor :db

    def initialize(pipeline, futures = [], client: pipeline, exception: true, tracker: nil)
      @pipeline = pipeline
      @client = client
      @futures = futures
      @exception = exception
      @tracker = tracker
    end

    include Commands

    def pipelined
      yield self
    end

    def multi
      transaction = MultiConnection.new(
        @pipeline, @futures, client: @client, exception: @exception, tracker: @tracker
      )
      send_command([:multi])
      size = @futures.size
      yield transaction
      multi_future = MultiFuture.new(@futures[size..-1])
      @pipeline.call_v([:exec]) do |result|
        multi_future._set(result)
      end
      @futures << multi_future
      multi_future
    end

    def apply_tracked_state
      return unless @tracker

      @futures.each do |future|
        result = future._result
        @tracker.call(future._command, result) if result == "OK"
      end
    end

    private

    def synchronize
      yield self
    end

    def send_command(command, &block)
      future = Future.new(command, block, @exception)
      @pipeline.call_v(command) do |result|
        future._set(result)
      end
      @futures << future
      future
    end

    def send_blocking_command(command, timeout, &block)
      future = Future.new(command, block, @exception)
      @pipeline.blocking_call_v(timeout, command) do |result|
        future._set(result)
      end
      @futures << future
      future
    end
  end

  class MultiConnection < PipelinedConnection
    def multi
      raise Redis::BaseError, "Can't nest multi transaction"
    end

    private

    # Blocking commands inside transaction behave like non-blocking.
    # It shouldn't be done though.
    # https://redis.io/commands/blpop/#blpop-inside-a-multi--exec-transaction
    def send_blocking_command(command, _timeout, &block)
      send_command(command, &block)
    end
  end

  class FutureNotReady < RuntimeError
    def initialize
      super("Value will be available once the pipeline executes.")
    end

    def exception(*)
      frozen? ? dup : super
    end
  end

  class Future < BasicObject
    FutureNotReady = ::Redis::FutureNotReady.new.freeze

    def initialize(command, coerce, exception)
      @command = command
      @object = FutureNotReady
      @coerce = coerce
      @exception = exception
    end

    def inspect
      "<Redis::Future #{@command.inspect}>"
    end

    def _set(object)
      @object = @coerce && !object.is_a?(::StandardError) ? @coerce.call(object) : object
      value
    end

    def _set_unless_error(object)
      _set(object) unless @object.is_a?(::StandardError)
    end

    def _command
      @command
    end

    def _result
      @object
    end

    def value
      ::Kernel.raise(@object) if @exception && @object.is_a?(::StandardError)
      @object
    end

    def is_a?(other)
      self.class.ancestors.include?(other)
    end

    def class
      Future
    end
  end

  class MultiFuture < Future
    def initialize(futures)
      @futures = futures
      @command = [:exec]
      @object = FutureNotReady
    end

    def _set(replies)
      @object = if replies && !replies.is_a?(::StandardError)
        @futures.map.with_index do |future, index|
          future._set(replies[index])
          future.value
        end
      elsif replies.is_a?(::StandardError)
        @futures.each { |future| future._set_unless_error(replies) }
        replies
      else
        replies
      end
    end
  end
end

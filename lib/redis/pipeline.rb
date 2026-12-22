# frozen_string_literal: true

require "delegate"

class Redis
  class PipelinedConnection
    attr_accessor :db

    def initialize(pipeline, futures = [], client: pipeline, exception: true, tracker: nil, deferred: false)
      @pipeline = pipeline
      @client = client
      @futures = futures
      @exception = exception
      @tracker = tracker
      @deferred = deferred
      @raw_replies = []
    end

    include Commands

    def pipelined
      yield self
    end

    def multi
      transaction = MultiConnection.new(
        @pipeline, @futures,
        client: @client, exception: @exception, tracker: @tracker, deferred: @deferred
      )
      send_command([:multi])
      size = @futures.size
      yield transaction
      multi_future = MultiFuture.new(@futures[size..-1])
      if @deferred
        @pipeline.call_v([:exec])
      else
        @pipeline.call_v([:exec]) do |result|
          @raw_replies << [[:exec], result]
          multi_future._set(result)
        end
      end
      @futures << multi_future
      multi_future
    end

    def apply_tracked_state(raw_results = nil)
      return unless @tracker

      if raw_results
        @futures.each_with_index do |future, index|
          break if index >= raw_results.length

          @tracker.call(future._command, raw_results[index])
        end
      else
        @raw_replies.each do |command, result|
          @tracker.call(command, result)
        end
      end
    end

    def coerce_results(raw_results)
      raw_results.each_with_index.map do |result, index|
        future = @futures[index]
        if future
          future._set(result)
        elsif result.is_a?(::StandardError) && @exception
          raise result
        else
          result
        end
      end
    end

    private

    def synchronize
      yield self
    end

    def send_command(command, &block)
      future = Future.new(command, block, @exception)
      if @deferred
        @pipeline.call_v(command)
      else
        @pipeline.call_v(command) do |result|
          @raw_replies << [command, result]
          future._set(result)
        end
      end
      @futures << future
      future
    end

    def send_blocking_command(command, timeout, &block)
      future = Future.new(command, block, @exception)
      if @deferred
        @pipeline.blocking_call_v(timeout, command)
      else
        @pipeline.blocking_call_v(timeout, command) do |result|
          @raw_replies << [command, result]
          future._set(result)
        end
      end
      @futures << future
      future
    end
  end

  class MultiCommandRecorder
    attr_reader :commands

    def initialize
      @commands = []
    end

    def call_v(command)
      @commands << command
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

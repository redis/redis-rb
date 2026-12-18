# frozen_string_literal: true

require "delegate"

class Redis
  class PipelinedConnection
    def initialize(pipeline, futures = [], client: pipeline, exception: true, selections: nil)
      @pipeline = pipeline
      @client = client
      @futures = futures
      @exception = exception
      @selections = selections || []
    end

    include Commands

    def pipelined
      yield self
    end

    # Return the last queued database whose SELECT reply succeeded.
    def db
      @selections.reverse_each do |queued_db, reply|
        return queued_db if select_succeeded?(reply)
      end
      nil
    end

    def multi
      transaction = MultiConnection.new(
        @pipeline, @futures, client: @client, exception: @exception, selections: @selections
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

    private

    def synchronize
      yield self
    end

    def select_succeeded?(reply)
      !reply.value.is_a?(StandardError)
    rescue StandardError
      false
    end

    def send_command(command, &block)
      future = Future.new(command, block, @exception)
      @pipeline.call_v(command) do |result|
        future._set(result)
      end
      @futures << future
      track_selection(command, future)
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

    def track_selection(command, future)
      return unless command.is_a?(Array) && command.size == 2

      name = command[0]
      return unless name == :select || (name.is_a?(String) && name.casecmp?("select"))

      @selections << [command[1], future]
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

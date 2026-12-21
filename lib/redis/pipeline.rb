# frozen_string_literal: true

require "delegate"

class Redis
  class PipelinedConnection
    Selection = Struct.new(:kind, :value, :index, :result, :settled, :connection) do
      def settle(reply)
        return if settled

        self.result = reply
        self.settled = true
      end

      def succeeded?
        return false unless settled

        case kind
        when :select
          result == "OK"
        when :reset
          result == "RESET"
        else
          false
        end
      end
    end

    def initialize(pipeline, futures = [], client: pipeline, exception: true, selections: nil, error_state: nil,
                   connection_proc: nil)
      @pipeline = pipeline
      @client = client
      @futures = futures
      @exception = exception
      @selections = selections || []
      @error_state = error_state || { error: nil }
      @connection_proc = connection_proc
      @raw_transaction = nil
      @command_index = 0
    end

    include Commands

    def error
      @error_state[:error]
    end

    def pipelined
      yield self
    end

    # Return the last queued database selection whose SELECT or RESET reply succeeded.
    def db_selection
      @selections.reverse_each do |selection|
        return selection if selection.succeeded?
      end
      nil
    end

    def db
      db_selection&.value
    end

    def settle_selections_from_results(results)
      @selections.each do |selection|
        next if selection.index.nil? || selection.index >= results.size
        next if selection.settled

        settle_selection(selection, results[selection.index])
      end
    end

    def multi
      transaction_selections = []
      transaction = MultiConnection.new(
        @pipeline,
        @futures,
        client: @client,
        exception: @exception,
        selections: transaction_selections,
        error_state: @error_state,
        connection_proc: @connection_proc
      )
      send_command([:multi], internal: true)
      size = @futures.size
      yield transaction
      multi_future = MultiFuture.new(
        @futures[size..-1], exception: @exception, selections: transaction_selections
      )
      @selections.concat(transaction_selections)
      @pipeline.call_v([:exec]) do |result|
        begin
          selection_connection = @connection_proc&.call
          returned = multi_future._set(result, selection_connection)
        rescue StandardError => conversion_error
          record_error(conversion_error, force: true)
          returned = result
        else
          record_error(multi_future.error) if multi_future.error
        end
        returned
      end
      @futures << multi_future
      multi_future
    end

    private

    def synchronize
      yield self
    end

    def send_command(command, internal: false, &block)
      future = Future.new(command, block, @exception)
      selection = track_selection(command, next_command_index)
      @pipeline.call_v(command) do |result|
        handle_reply(result, future, selection, command, internal)
      end
      @futures << future
      future
    end

    def send_blocking_command(command, timeout, &block)
      future = Future.new(command, block, @exception)
      selection = track_selection(command, next_command_index)
      @pipeline.blocking_call_v(timeout, command) do |result|
        handle_reply(result, future, selection, command, false)
      end
      @futures << future
      future
    end

    def next_command_index
      index = @command_index
      @command_index += 1
      index
    end

    def track_selection(command, index)
      return unless command.is_a?(Array)

      name = command.first.to_s
      selection = if command.size == 2 && name.casecmp?("select")
        Selection.new(:select, command[1], index, nil, false)
      elsif command.size == 1 && name.casecmp?("reset")
        Selection.new(:reset, 0, index, nil, false)
      end
      return unless selection

      @selections << selection
      selection
    end

    def handle_reply(result, future, selection, command = nil, internal = false)
      selection = handle_raw_transaction(command, result, selection) unless internal
      settle_selection(selection, result)
      if error
        result
      elsif @exception && result.is_a?(::StandardError)
        future._set(result)
        record_error(result)
        result
      else
        begin
          future._set(result)
        rescue StandardError => conversion_error
          record_error(conversion_error, force: true)
          result
        end
      end
    end

    # Raw MULTI/EXEC commands in a pipeline queue replies without going through
    # #multi. Defer queued selections until EXEC returns their results.
    def handle_raw_transaction(command, result, selection)
      return selection unless command.is_a?(Array)

      name = command.first.to_s
      if command.size == 1 && name.casecmp?("multi")
        @raw_transaction = { position: 0, selections: [] } if result == "OK"
        return selection
      elsif command.size == 1 && name.casecmp?("discard")
        @raw_transaction = nil if result == "OK"
        return selection
      elsif command.size == 1 && name.casecmp?("exec")
        transaction = @raw_transaction
        @raw_transaction = nil
        if transaction && result.is_a?(::Array)
          transaction[:selections].each do |position, queued_selection|
            settle_selection(queued_selection, result[position])
          end
        end
        return selection
      end

      if (transaction = @raw_transaction) && result == "QUEUED"
        position = transaction[:position]
        transaction[:position] += 1
        transaction[:selections] << [position, selection] if selection
        return nil
      end

      selection
    end

    def settle_selection(selection, result)
      return unless selection

      was_settled = selection.settled
      selection.settle(result)
      selection.connection = @connection_proc&.call if !was_settled && selection.succeeded?
    end

    def record_error(error, force: false)
      return unless (force || @exception) && error.is_a?(::StandardError)

      @error_state[:error] ||= error
    end
  end

  class MultiConnection < PipelinedConnection
    def multi
      raise Redis::BaseError, "Can't nest multi transaction"
    end

    private

    # Replies inside MULTI are "QUEUED"; only the EXEC reply settles them.
    def handle_reply(result, future, _selection, command = nil, internal = false)
      super(result, future, nil, command, internal)
    end

    def handle_raw_transaction(_command, _result, selection)
      selection
    end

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
      @object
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
    attr_reader :error

    def initialize(futures, exception: false, selections: [])
      @futures = futures
      @exception = exception
      @selections = selections
      @command = [:exec]
      @object = FutureNotReady
      @error = nil
    end

    def _set(replies, selection_connection = nil)
      settle_selections(replies, selection_connection)
      if replies && !replies.is_a?(::StandardError)
        failed = false
        values = []
        @futures.each_with_index do |future, index|
          reply = replies[index]
          if @exception && failed
            values << reply
            next
          end

          future._set(reply)
          if @exception && reply.is_a?(::StandardError)
            failed = true
            @error ||= reply
            values << reply
          else
            values << future.value
          end
        end
        @object = values unless failed
        @object
      elsif replies.is_a?(::StandardError)
        @futures.each { |future| future._set_unless_error(replies) }
        @error ||= replies if @exception
        @object = replies
      else
        @object = replies
      end
    end

    private

    def settle_selections(replies, selection_connection)
      @selections.each do |selection|
        next if selection.settled

        reply = replies.is_a?(::Array) ? replies[selection.index] : replies
        selection.settle(reply)
        selection.connection = selection_connection if selection.succeeded?
      end
    end
  end
end

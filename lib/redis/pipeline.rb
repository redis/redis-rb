# frozen_string_literal: true

require "delegate"

class Redis
  class PipelinedConnection
    def self.snapshot_command(command)
      return command unless command.is_a?(Array)

      command.map { |argument| snapshot_argument(argument) }
    end

    def self.snapshot_argument(argument)
      case argument
      when String
        argument.dup
      when Array
        argument.map { |element| snapshot_argument(element) }
      when Hash
        argument.each_with_object({}) do |(key, value), copy|
          copy[snapshot_argument(key)] = snapshot_argument(value)
        end
      else
        argument
      end
    end
    private_class_method :snapshot_argument

    Selection = Struct.new(:kind, :value, :index, :result, :settled, :connection, :order) do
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

    DeferredReply = Struct.new(:result, :future, :connection, :selection_connection, :exec, :selection)

    def initialize(pipeline, futures = [], client: pipeline, exception: true, selections: nil, error_state: nil,
                   connection_proc: nil, raw_transaction_reader: nil, raw_transaction_writer: nil, order_state: nil,
                   defer_replies: false, deferred_replies: nil, standalone: false,
                   command_index_state: nil, transaction_queue: nil)
      @pipeline = pipeline
      @client = client
      @futures = futures
      @exception = exception
      @selections = selections || []
      @error_state = error_state || { error: nil }
      @connection_proc = connection_proc
      @raw_transaction_reader = raw_transaction_reader
      @raw_transaction_writer = raw_transaction_writer
      @order_state = order_state || { next: 0 }
      @defer_replies = defer_replies
      @deferred_replies = deferred_replies || []
      @standalone = standalone
      @executing_connection = nil
      @executing_connection_resolved = false
      @command_index_state = command_index_state || { next: 0 }
      @transaction_queue = transaction_queue
    end

    include Commands

    def error
      @error_state[:error]
    end

    def pipelined
      yield self
    end

    # Return the last queued database selection whose SELECT or RESET reply succeeded,
    # ordered by the command's queue position across parent and nested connections.
    def db_selection
      @selections.select(&:succeeded?).max_by(&:order)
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

    def finish_replies
      @deferred_replies.map do |deferred|
        if deferred.exec
          complete_multi_reply(deferred)
        else
          deferred.connection.send(:complete_reply, deferred.result, deferred.future)
        end
      end
    end

    def multi
      transaction_selections = []
      transaction_queue = []
      transaction_index_state = { next: 0 }
      transaction = MultiConnection.new(
        @pipeline,
        @futures,
        client: @client,
        exception: @exception,
        selections: transaction_selections,
        error_state: @error_state,
        connection_proc: @connection_proc,
        order_state: @order_state,
        defer_replies: @defer_replies,
        deferred_replies: @deferred_replies,
        standalone: @standalone,
        command_index_state: transaction_index_state,
        transaction_queue: transaction_queue,
        raw_transaction_reader: @raw_transaction_reader,
        raw_transaction_writer: @raw_transaction_writer
      )
      send_command([:multi], internal: true)
      size = @futures.size
      previous_selections = @selections
      previous_index_state = @command_index_state
      previous_transaction_queue = @transaction_queue
      @selections = transaction_selections
      @command_index_state = transaction_index_state
      @transaction_queue = transaction_queue
      begin
        yield transaction
      ensure
        @selections = previous_selections
        @command_index_state = previous_index_state
        @transaction_queue = previous_transaction_queue
      end
      multi_selections = []
      multi_future = MultiFuture.new(
        @futures[size..-1], exception: @exception, selections: multi_selections
      )
      @selections.concat(transaction_selections)
      @pipeline.call_v([:exec]) do |result|
        selection_connection = executing_connection
        transaction_queue.each_with_index do |selection, index|
          next unless selection

          selection.index = index
          multi_selections << selection
        end
        if @defer_replies
          multi_future.settle_selections(result, selection_connection)
          @deferred_replies << DeferredReply.new(result, multi_future, self, selection_connection, true)
          result
        else
          begin
            if error
              multi_future.settle_selections(result, selection_connection)
              returned = result
            else
              returned = multi_future._set(result, selection_connection)
            end
          rescue StandardError => conversion_error
            record_error(conversion_error, force: true)
            returned = result
          else
            record_error(multi_future.error) if multi_future.error
          end
          returned
        end
      end
      @futures << multi_future
      multi_future
    end

    private

    def synchronize
      yield self
    end

    def send_command(command, internal: false, &block)
      command = snapshot_command(command)
      future = Future.new(command, block, @exception)
      order = next_order
      selection = track_selection(command, next_command_index, order)
      transaction_queue = @transaction_queue
      @pipeline.call_v(command) do |result|
        track_transaction_queue(transaction_queue, command, result, selection)
        if @defer_replies
          prepare_reply(result, selection, command, internal, order)
          deferred = DeferredReply.new(result, future, self, nil, false, selection)
          @deferred_replies << deferred
          track_standalone_deferred(deferred, command) if @standalone
          result
        else
          handle_reply(result, future, selection, command, internal, order)
        end
      end
      @futures << future
      future
    end

    def send_blocking_command(command, timeout, &block)
      command = snapshot_command(command)
      future = Future.new(command, block, @exception)
      order = next_order
      selection = track_selection(command, next_command_index, order)
      transaction_queue = @transaction_queue
      @pipeline.blocking_call_v(timeout, command) do |result|
        track_transaction_queue(transaction_queue, command, result, selection)
        if @defer_replies
          prepare_reply(result, selection, command, false, order)
          deferred = DeferredReply.new(result, future, self, nil, false, selection)
          @deferred_replies << deferred
          track_standalone_deferred(deferred, command) if @standalone
          result
        else
          handle_reply(result, future, selection, command, false, order)
        end
      end
      @futures << future
      future
    end

    def next_command_index
      index = @command_index_state[:next]
      @command_index_state[:next] += 1
      index
    end

    def track_transaction_queue(queue, command, result, selection)
      return unless queue && command.is_a?(Array)

      name = command.first.to_s
      if result == "QUEUED"
        queue << selection
      elsif result == "RESET" && name.casecmp?("reset")
        queue.clear
      elsif result == "OK" && (name.casecmp?("discard") || name.casecmp?("multi"))
        queue.clear
      elsif name.casecmp?("exec")
        queue.clear
      end
    end

    def next_order
      order = @order_state[:next]
      @order_state[:next] += 1
      order
    end

    def track_selection(command, index, order)
      return unless command.is_a?(Array)

      name = command.first.to_s
      selection = if command.size == 2 && name.casecmp?("select")
        Selection.new(:select, snapshot_db_arg(command[1]), index, nil, false, nil, order)
      elsif command.size == 1 && name.casecmp?("reset")
        Selection.new(:reset, 0, index, nil, false, nil, order)
      end
      return unless selection

      @selections << selection
      selection
    end

    def handle_reply(result, future, selection, command = nil, internal = false, order = nil)
      prepare_reply(result, selection, command, internal, order)
      complete_reply(result, future)
    end

    def prepare_reply(result, selection, command, internal, order)
      connection = executing_connection
      unless internal
        selection = handle_raw_transaction(command, result, selection, connection, order)
      end
      settle_selection(selection, result, connection) unless result == "QUEUED"
    end

    def complete_reply(result, future)
      if error
        result
      elsif @exception && result.is_a?(::StandardError)
        future._set(result)
        record_error(result)
        result
      else
        begin
          future._set(result)
          future.value
        rescue StandardError => conversion_error
          record_error(conversion_error, force: true)
          result
        end
      end
    end

    def complete_multi_reply(deferred)
      return deferred.result if error

      result = deferred.result
      begin
        returned = deferred.future._set(result, deferred.selection_connection)
      rescue StandardError => conversion_error
        record_error(conversion_error, force: true)
        returned = result
      else
        record_error(deferred.future.error) if deferred.future.error
      end
      returned
    end

    # Raw MULTI/EXEC commands queue replies without going through #multi. The
    # transaction state lives on the Redis client so commands can span pipeline
    # boundaries, and only the last successful SELECT/RESET at EXEC applies.
    def handle_raw_transaction(command, result, selection, connection, order)
      return selection unless command.is_a?(Array)

      name = command.first.to_s
      if command.size == 1 && name.casecmp?("multi")
        store_raw_transaction({ connection: connection, position: 0, selections: [] }) if result == "OK"
        return selection
      elsif command.size == 1 && name.casecmp?("discard")
        store_raw_transaction(nil) if result == "OK"
        return selection
      elsif command.size == 1 && name.casecmp?("exec")
        transaction = active_raw_transaction(connection)
        store_raw_transaction(nil)
        if transaction && result.is_a?(::Array)
          winner = last_successful_raw_selection(transaction, result)
          if winner
            position, kind, value = winner
            raw_selection = Selection.new(kind, value, nil, nil, false, nil, order)
            @selections << raw_selection
            settle_selection(raw_selection, result[position], connection)
          end
        end
        return selection
      elsif command.size == 1 && name.casecmp?("reset") && result == "RESET"
        store_raw_transaction(nil)
        return selection
      end

      if (transaction = active_raw_transaction(connection)) && result == "QUEUED"
        position = transaction[:position]
        transaction[:position] += 1
        if command.size == 2 && name.casecmp?("select")
          transaction[:selections] << [position, :select, snapshot_db_arg(command[1])]
        elsif command.size == 1 && name.casecmp?("reset")
          transaction[:selections] << [position, :reset, 0]
        end
        return nil
      end

      selection
    end

    def snapshot_command(command)
      self.class.snapshot_command(command)
    end

    def snapshot_db_arg(db)
      db.is_a?(String) ? db.dup : db
    end

    def active_raw_transaction(connection)
      transaction = @raw_transaction_reader&.call
      return unless transaction
      return transaction if transaction[:connection].equal?(connection)

      store_raw_transaction(nil)
      nil
    end

    def store_raw_transaction(transaction)
      @raw_transaction_writer&.call(transaction)
    end

    def last_successful_raw_selection(transaction, replies)
      transaction[:selections].reverse_each do |position, kind, value|
        next if position >= replies.size

        expected = kind == :reset ? "RESET" : "OK"
        return [position, kind, value] if replies[position] == expected
      end
      nil
    end

    # Resolve the socket once, before any reply converter runs, so a converter
    # that reconnects cannot bind a later selection to the replacement socket.
    def executing_connection
      unless @executing_connection_resolved
        @executing_connection = @connection_proc&.call
        @executing_connection_resolved = true
      end
      @executing_connection
    end

    def settle_selection(selection, result, connection = executing_connection)
      return unless selection

      was_settled = selection.settled
      selection.settle(result)
      selection.connection = connection if !was_settled && selection.succeeded?
    end

    def record_error(error, force: false)
      return unless (force || @exception) && error.is_a?(::StandardError)

      @error_state[:error] ||= error
    end
  end

  class MultiConnection < PipelinedConnection
    class StagedPipeline
      def initialize
        @commands = []
      end

      def call_v(command, &block)
        @commands << [Redis::PipelinedConnection.snapshot_command(command), block]
      end

      def empty?
        @commands.empty?
      end

      def replay(raw_pipeline)
        @commands.each do |command, block|
          raw_pipeline.call_v(command, &block)
        end
      end
    end

    def multi
      raise Redis::BaseError, "Can't nest multi transaction"
    end

    def settle_standalone_selections(exec_reply)
      return unless exec_reply.is_a?(::Array)

      standalone_queued_deferreds.each_with_index do |deferred, exec_index|
        selection = deferred.selection
        next unless selection && !selection.settled

        settle_selection(selection, exec_reply[exec_index], executing_connection)
      end
    end

    def finish_standalone_results(raw_results)
      return [] if @deferred_replies.empty?

      raw_error = raw_results.find { |result| result.is_a?(::StandardError) }
      exec_reply = raw_results.last
      raise raw_error if raw_error
      return nil if exec_reply.nil?
      return exec_reply unless exec_reply.is_a?(::Array)

      values = []
      standalone_queued_deferreds.each_with_index do |deferred, exec_index|
        reply = exec_reply[exec_index]
        if reply.is_a?(::StandardError)
          raise error if error

          raise reply
        end

        values << complete_reply(reply, deferred.future)
      end
      raise error if error

      values
    end

    private

    def standalone_queued_deferreds
      @standalone_queued_deferreds ||= []
    end

    def track_standalone_deferred(deferred, command)
      return unless @standalone

      queued = standalone_queued_deferreds
      name = command.is_a?(Array) ? command.first.to_s : ""
      result = deferred.result
      if result == "QUEUED"
        queued << deferred
      elsif result == "RESET" && name.casecmp?("reset")
        queued.clear
      elsif result == "OK" && (name.casecmp?("discard") || name.casecmp?("multi"))
        queued.clear
      elsif name.casecmp?("exec")
        queued.clear
      end
    end

    # Replies inside MULTI are usually "QUEUED"; only EXEC settles those.
    # RESET and commands after an early abort can reply immediately.
    def prepare_reply(result, selection, _command, _internal, _order)
      return if result == "QUEUED" || !selection

      expected = selection.kind == :reset ? "RESET" : "OK"
      return unless result == expected

      store_raw_transaction(nil) if selection.kind == :reset
      settle_selection(selection, result, executing_connection)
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

    def settle_selections(replies, selection_connection = nil)
      @selections.each do |selection|
        next if selection.settled

        reply = replies.is_a?(::Array) ? replies[selection.index] : replies
        selection.settle(reply)
        selection.connection = selection_connection if selection.succeeded?
      end
    end
  end
end

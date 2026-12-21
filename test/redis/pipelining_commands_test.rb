# frozen_string_literal: true

require "helper"

class TestPipeliningCommands < Minitest::Test
  include Helper::Client

  def test_bulk_commands
    r.pipelined do |p|
      p.lpush "foo", "s1"
      p.lpush "foo", "s2"
    end

    assert_equal 2, r.llen("foo")
    assert_equal "s2", r.lpop("foo")
    assert_equal "s1", r.lpop("foo")
  end

  def test_multi_bulk_commands
    r.pipelined do |p|
      p.mset("foo", "s1", "bar", "s2")
      p.mset("baz", "s3", "qux", "s4")
    end

    assert_equal "s1", r.get("foo")
    assert_equal "s2", r.get("bar")
    assert_equal "s3", r.get("baz")
    assert_equal "s4", r.get("qux")
  end

  def test_bulk_and_multi_bulk_commands_mixed
    r.pipelined do |p|
      p.lpush "foo", "s1"
      p.lpush "foo", "s2"
      p.mset("baz", "s3", "qux", "s4")
    end

    assert_equal 2, r.llen("foo")
    assert_equal "s2", r.lpop("foo")
    assert_equal "s1", r.lpop("foo")
    assert_equal "s3", r.get("baz")
    assert_equal "s4", r.get("qux")
  end

  def test_multi_bulk_and_bulk_commands_mixed
    r.pipelined do |p|
      p.mset("baz", "s3", "qux", "s4")
      p.lpush "foo", "s1"
      p.lpush "foo", "s2"
    end

    assert_equal 2, r.llen("foo")
    assert_equal "s2", r.lpop("foo")
    assert_equal "s1", r.lpop("foo")
    assert_equal "s3", r.get("baz")
    assert_equal "s4", r.get("qux")
  end

  def test_pipelined_with_an_empty_block
    r.pipelined do
    end

    assert_equal 0, r.dbsize
  end

  def test_returning_the_result_of_a_pipeline
    result = r.pipelined do |p|
      p.set "foo", "bar"
      p.get "foo"
      p.get "bar"
    end

    assert_equal ["OK", "bar", nil], result
  end

  def test_pipeline_propagates_error_from_nested_transaction
    assert_raises(Redis::CommandError) do
      r.pipelined do |pipeline|
        pipeline.multi do |transaction|
          transaction.call("doesnt_exist")
          transaction.set("key", "value")
        end
      end
    end
  end

  def test_assignment_of_results_inside_the_block
    r.pipelined do |p|
      @first = p.sadd?("foo", 1)
      @second = p.sadd?("foo", 1)
    end

    assert_equal true, @first.value
    assert_equal false, @second.value
  end

  # Although we could support accessing the values in these futures,
  # it doesn't make a lot of sense.
  def test_assignment_of_results_inside_the_block_with_errors
    assert_raises(Redis::CommandError) do
      r.pipelined do |p|
        p.doesnt_exist
        @first = p.sadd?("foo", 1)
        @second = p.sadd?("foo", 1)
      end
    end

    assert_raises(Redis::FutureNotReady) { @first.value }
    assert_raises(Redis::FutureNotReady) { @second.value }
  end

  def test_assignment_of_results_inside_the_block_without_raising_exception
    r.pipelined(exception: false) do |p|
      @first = p.doesnt_exist
      @second = p.sadd?("foo", 1)
      @third = p.sadd?("foo", 1)
    end

    assert_equal RedisClient::CommandError, @first.value.class
    assert_equal true, @second.value
    assert_equal false, @third.value
  end

  def test_assignment_of_results_inside_a_nested_block
    r.pipelined do |p|
      @first = p.sadd?("foo", 1)

      p.pipelined do |p2|
        @second = p2.sadd?("foo", 1)
      end
    end

    assert_equal true, @first.value
    assert_equal false, @second.value
  end

  def test_nested_pipelining_returns_without_raising_exception
    result = r.pipelined(exception: false) do |p1|
      p1.doesnt_exist
      p1.set("foo", "42")
      p1.pipelined do |p2|
        p2.doesnt_exist_again
        p2.set("bar", "99")
      end
    end

    assert result[0].is_a?(RedisClient::CommandError)
    assert_equal ["doesnt_exist"], result[0].command

    assert_equal "OK", result[1]

    assert result[2].is_a?(RedisClient::CommandError)
    assert_equal ["doesnt_exist_again"], result[2].command

    assert_equal "OK", result[3]

    assert_equal "42", r.get("foo")
    assert_equal "99", r.get("bar")
  end

  def test_futures_raise_when_confused_with_something_else
    r.pipelined do |p|
      @result = p.sadd?("foo", 1)
    end

    assert_raises(NoMethodError) { @result.to_s }
  end

  def test_futures_raise_when_trying_to_access_their_values_too_early
    r.pipelined do |p|
      assert_raises(Redis::FutureNotReady) do
        p.sadd("foo", 1).value
      end
    end
  end

  def test_futures_raise_a_new_error_each_time_they_are_accessed_too_early
    r.pipelined do |p|
      future = p.sadd("foo", 1)
      first = assert_raises(Redis::FutureNotReady) { future.value }
      second = assert_raises(Redis::FutureNotReady) { future.value }

      refute_same first, second
      refute_nil first.backtrace
    end
  end

  def test_pipeline_raises_exception_returned_by_reply_converter
    error = assert_raises(RuntimeError) do
      r.pipelined do |p|
        p.call("PING") { RuntimeError.new("decode failed") }
      end
    end

    assert_equal "decode failed", error.message
  end

  def test_futures_raise_when_command_errors_and_needs_transformation
    assert_raises(Redis::CommandError) do
      r.pipelined do |p|
        p.zadd("set", "1", "one")
        @result = p.zincryby("set", "fail", "one")
      end
    end
  end

  def test_futures_can_be_identified
    r.pipelined do |p|
      @result = p.sadd("foo", 1)
    end

    assert_equal true, @result.is_a?(Redis::Future)
    assert_equal true, @result.is_a?(::BasicObject)
    assert_equal Redis::Future, @result.class
  end

  def test_returning_the_result_of_an_empty_pipeline
    result = r.pipelined do
    end

    assert_equal [], result
  end

  def test_nesting_pipeline_blocks
    r.pipelined do |p|
      p.set("foo", "s1")
      p.pipelined do |p2|
        p2.set("bar", "s2")
      end
    end

    assert_equal "s1", r.get("foo")
    assert_equal "s2", r.get("bar")
  end

  def test_info_in_a_pipeline_returns_hash
    result = r.pipelined do |p|
      p.info
    end

    assert result.first.is_a?(Hash)
  end

  def test_config_get_in_a_pipeline_returns_hash
    result = r.pipelined do |p|
      p.config(:get, "*")
    end

    assert result.first.is_a?(Hash)
  end

  def test_hgetall_in_a_pipeline_returns_hash
    r.hmset("hash", "field", "value")
    future = nil
    result = r.pipelined do |p|
      future = p.hgetall("hash")
    end

    assert_equal([{ "field" => "value" }], result)
    assert_equal({ "field" => "value" }, future.value)
  end

  def test_zpopmax_in_a_pipeline_produces_future
    r.zadd("sortedset", 1.0, "value")
    future = nil
    result = r.pipelined do |pipeline|
      future = pipeline.zpopmax("sortedset")
    end

    assert_equal [["value", 1.0]], result
    assert_equal ["value", 1.0], future.value
  end

  def test_set_with_ifeq_in_a_pipeline_returns_boolean
    target_version "8.4.0" do
      r.set("foo", "bar")
      result = r.pipelined do |pipeline|
        pipeline.set("foo", "baz", ifeq: "bar")
        pipeline.set("foo", "qux", ifeq: "nope")
      end
      assert_equal [true, false], result
    end
  end

  def test_error_in_a_multi_in_a_non_raising_pipeline
    r.set("string", "value")
    future = nil

    r.pipelined(exception: false) do |pipeline|
      pipeline.multi do |transaction|
        future = transaction.sadd?("string", "member")
      end
    end

    assert_instance_of RedisClient::WrongTypeError, future.value
  end

  def test_exec_error_in_a_non_raising_pipeline
    queued_future = nil
    command_error_future = nil
    multi_future = nil
    result = r.pipelined(exception: false) do |pipeline|
      multi_future = pipeline.multi do |transaction|
        queued_future = transaction.set("key", "value")
        command_error_future = transaction.call("doesnt_exist")
      end
    end

    assert_instance_of RedisClient::CommandError, multi_future.value
    assert_same multi_future.value, result.last
    assert_same multi_future.value, queued_future.value
    assert_instance_of RedisClient::CommandError, command_error_future.value
    refute_same multi_future.value, command_error_future.value
  end

  def test_hgetall_in_a_multi_in_a_pipeline_returns_hash
    future = nil
    result = r.pipelined do |p|
      p.multi do |m|
        m.hmset("hash", "field", "value", "field2", "value2")
        future = m.hgetall("hash")
      end
    end

    if Gem::Version.new(Redis::VERSION) > Gem::Version.new("4.8")
      result = result.last
    end

    assert_equal({ "field" => "value", "field2" => "value2" }, result.last)
    assert_equal({ "field" => "value", "field2" => "value2" }, future.value)
  end

  def test_keys_in_a_pipeline
    r.set("key", "value")
    result = r.pipelined do |p|
      p.keys("*")
    end

    assert_equal ["key"], result.first
  end

  def test_pipeline_yields_a_connection
    r.pipelined do |p|
      p.set("foo", "bar")
    end

    assert_equal "bar", r.get("foo")
  end

  def test_pipelined_connection_preserves_positional_futures
    raw_pipeline = mock("raw pipeline")
    raw_pipeline.expects(:call_v).with([:ping]).yields("PONG")
    futures = []
    pipeline = Redis::PipelinedConnection.new(raw_pipeline, futures)

    future = pipeline.ping

    assert_same future, futures.last
  end

  def test_nested_transaction_preserves_client_defaults
    raw_pipeline = mock("raw pipeline")
    client = Struct.new(:db, :timeout).new(2, 3)
    migrate = [:migrate, "127.0.0.1", 6379, "key", 2, 3]
    raw_pipeline.expects(:call_v).with([:multi]).yields("OK")
    raw_pipeline.expects(:call_v).with(migrate).yields("QUEUED")
    raw_pipeline.expects(:call_v).with([:exec]).yields(["OK"])
    pipeline = Redis::PipelinedConnection.new(raw_pipeline, client: client)

    pipeline.multi do |transaction|
      transaction.migrate("key", host: "127.0.0.1", port: 6379)
    end
  end

  def test_pipeline_select
    r.select 1
    r.set("db", "1")

    r.pipelined do |p|
      p.select 2
      p.set("db", "2")
    end

    r.select 1
    assert_equal "1", r.get("db")

    r.select 2
    assert_equal "2", r.get("db")
  end

  def test_pipeline_interrupt_preserves_client
    original = r._client
    Redis::PipelinedConnection.stubs(:new).raises(Interrupt)
    assert_raises(Interrupt) { r.pipelined {} }
    assert_equal r._client, original
  end
end

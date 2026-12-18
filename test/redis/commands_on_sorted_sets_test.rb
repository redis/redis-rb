# frozen_string_literal: true

require "helper"

class TestCommandsOnSortedSets < Minitest::Test
  include Helper::Client
  include Lint::SortedSets

  # Core Redis never stores a NaN score, but Redis 7.2 normalizes any NaN a reply carries (Lua,
  # modules) to a "nan" bulk string under RESP2 and a NaN double under RESP3. Both must reach the
  # caller as Float::NAN instead of raising from Float("nan").
  def nan_reply
    PROTOCOL == 3 ? ",nan\r\n" : "$3\r\nnan\r\n"
  end

  def test_floatify_handles_nan
    assert_predicate Redis::Commands::Floatify.call("nan"), :nan?
    assert_predicate Redis::Commands::Floatify.call(Float::NAN), :nan?
    assert_equal Float::INFINITY, Redis::Commands::Floatify.call("inf")
  end

  def test_zscore_with_a_nan_reply
    redis_mock(zscore: ->(*_) { nan_reply }) do |redis|
      assert_predicate redis.zscore("foo", "s1"), :nan?
    end
  end

  def test_zincrby_with_a_nan_reply
    redis_mock(zincrby: ->(*_) { nan_reply }) do |redis|
      assert_predicate redis.zincrby("foo", 1, "s1"), :nan?
    end
  end

  def test_zrange_with_scores_with_a_nan_reply
    reply = if PROTOCOL == 3
      "*1\r\n*2\r\n$2\r\ns1\r\n,nan\r\n"
    else
      "*2\r\n$2\r\ns1\r\n$3\r\nnan\r\n"
    end

    redis_mock(zrange: ->(*_) { reply }) do |redis|
      member, score = redis.zrange("foo", 0, -1, with_scores: true).first

      assert_equal "s1", member
      assert_predicate score, :nan?
    end
  end

  def test_variadic_zset_store_keys
    target_version("6.2") do
      r.zadd 'foo', 1, 's1'
      r.zadd 'foo', 3, 's2'
      r.zadd 'bar', 2, 's1'
      r.zadd 'bar', 4, 's3'

      assert_equal 3, r.zunionstore('union', 'foo', 'bar')
      assert_equal %w[s1 s2 s3], r.zrange('union', 0, -1)

      assert_equal 1, r.zinterstore('intersection', 'foo', 'bar', weights: [2, 1], aggregate: :sum)
      assert_equal [['s1', 4.0]], r.zrange('intersection', 0, -1, with_scores: true)

      assert_equal 1, r.zdiffstore('difference', 'foo', 'bar')
      assert_equal ['s2'], r.zrange('difference', 0, -1)

      assert_equal 3, r.zunionstore('array_union', %w[foo bar])
      assert_equal %w[s1 s2 s3], r.zrange('array_union', 0, -1)
    end
  end
end

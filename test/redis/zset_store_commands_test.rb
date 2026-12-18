# frozen_string_literal: true

require "helper"

class TestZsetStoreCommands < Minitest::Test
  include Helper::Client

  def test_zset_store_commands_accept_splat_keys
    prefix = "zstore:#{object_id}:"
    z1 = "#{prefix}z1"
    z2 = "#{prefix}z2"
    r.zadd(z1, [[1, "a"], [2, "b"]])
    r.zadd(z2, [[2, "b"], [3, "c"]])

    assert_equal 3, r.zunionstore("#{prefix}zu", z1, z2)
    assert_equal %w[a c b], r.zrange("#{prefix}zu", 0, -1)
    assert_equal 1, r.zinterstore("#{prefix}zi", z1, z2)
    assert_equal %w[b], r.zrange("#{prefix}zi", 0, -1)
    assert_equal 1, r.zdiffstore("#{prefix}zd", z1, z2)
    assert_equal %w[a], r.zrange("#{prefix}zd", 0, -1)
    assert_equal 3, r.zunionstore("#{prefix}zw", z1, z2, weights: [1, 2])
    assert_equal 6.0, r.zscore("#{prefix}zw", "b")
    assert_equal 3, r.zunionstore("#{prefix}zwa", z1, z2, weights: [1, 2], aggregate: :max)
    assert_equal 4.0, r.zscore("#{prefix}zwa", "b")

    # The array form must keep working.
    assert_equal 3, r.zunionstore("#{prefix}za", [z1, z2])
  end

  def test_zset_store_commands_accept_three_splatted_keys_and_aggregate
    prefix = "zstore3:#{object_id}:"
    z1 = "#{prefix}z1"
    z2 = "#{prefix}z2"
    z3 = "#{prefix}z3"
    r.zadd(z1, [[1, "a"], [2, "b"]])
    r.zadd(z2, [[3, "b"], [4, "c"]])
    r.zadd(z3, [[5, "b"], [6, "d"]])

    assert_equal 4, r.zunionstore("#{prefix}zu", z1, z2, z3)
    assert_equal 10.0, r.zscore("#{prefix}zu", "b")
    assert_equal 1, r.zinterstore("#{prefix}zi", z1, z2, z3)
    assert_equal %w[b], r.zrange("#{prefix}zi", 0, -1)
    assert_equal 10.0, r.zscore("#{prefix}zi", "b")
    assert_equal 1, r.zdiffstore("#{prefix}zd", z1, z2, z3)
    assert_equal %w[a], r.zrange("#{prefix}zd", 0, -1)

    assert_equal 4, r.zunionstore("#{prefix}zmax", z1, z2, z3, aggregate: :max)
    assert_equal 5.0, r.zscore("#{prefix}zmax", "b")
    assert_equal 4, r.zunionstore("#{prefix}zmin", z1, z2, z3, aggregate: :min)
    assert_equal 2.0, r.zscore("#{prefix}zmin", "b")
  end
end

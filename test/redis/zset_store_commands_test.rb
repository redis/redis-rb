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
    assert_equal 1, r.zdiffstore("#{prefix}zd", z1, z2)
    assert_equal 3, r.zunionstore("#{prefix}zw", z1, z2, weights: [1, 2])

    # The array form must keep working.
    assert_equal 3, r.zunionstore("#{prefix}za", [z1, z2])
  end
end

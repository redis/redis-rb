# frozen_string_literal: true

require "helper"

class TestLpos < Minitest::Test
  include Helper::Client

  def test_lpos_returns_indexes_and_supports_options
    key = "lpos:#{object_id}"
    r.rpush(key, %w[a b a c a])

    assert_equal 0, r.lpos(key, "a")
    assert_equal 2, r.lpos(key, "a", rank: 2)
    assert_equal [0, 2, 4], r.lpos(key, "a", count: 0)
    assert_equal [0, 2], r.lpos(key, "a", count: 2)
    assert_nil r.lpos(key, "missing")
    assert_equal [], r.lpos(key, "missing", count: 0)
    assert_equal 4, r.lpos(key, "a", rank: -1)
    assert_equal 2, r.lpos(key, "a", rank: 2, maxlen: 3)
  end
end

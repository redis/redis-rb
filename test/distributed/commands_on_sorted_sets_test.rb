# frozen_string_literal: true

require "helper"

class TestDistributedCommandsOnSortedSets < Minitest::Test
  include Helper::Distributed
  include Lint::SortedSets

  def test_zrangestore
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zinter
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zintercard_with_keys_on_different_nodes
    assert_raises(Redis::Distributed::CannotDistribute) do
      r.zintercard('foo', 'bar')
    end
  end

  def test_zinter_with_aggregate
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zinter_with_weights
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zinterstore
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zinterstore_with_aggregate
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zinterstore_with_weights
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zlexcount
    # Not implemented yet
  end

  def test_zpopmax
    # Not implemented yet
  end

  def test_zpopmin
    # Not implemented yet
  end

  def test_zrangebylex
    # Not implemented yet
  end

  def test_zremrangebylex
    # Not implemented yet
  end

  def test_zrevrangebylex
    # Not implemented yet
  end

  def test_zscan
    # Not implemented yet
  end

  def test_zunion
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zunion_with_aggregate
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zunion_with_weights
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zunionstore
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zunionstore_with_aggregate
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zunionstore_with_weights
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zdiff
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zdiffstore
    assert_raises(Redis::Distributed::CannotDistribute) { super }
  end

  def test_zmpop_with_array_keys
    r.add_node("redis://127.0.0.1:#{PORT}/14")
    r.flushdb

    r.zadd('{1}foo', %w[0 a 1 b])
    assert_equal ['{1}foo', [['a', 0.0]]], r.zmpop(['{1}foo', '{1}missing'])
    assert_equal ['{1}foo', [['b', 1.0]]], r.bzmpop(0.1, ['{1}foo', '{1}missing'])

    assert_raises(Redis::Distributed::CannotDistribute) { r.zmpop(['foo', 'bar']) }
    assert_raises(Redis::Distributed::CannotDistribute) { r.bzmpop(0.1, ['foo', 'bar']) }
  end
end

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

  def test_zmpop_with_array_keys
    target_version "7.0" do
      r.zadd("{1}foo", [[0, "a"], [1, "b"]])
      r.zadd("{1}foo2", [[0, "c"], [1, "d"]])

      assert_equal ["{1}foo", [["a", 0.0]]], r.zmpop(["{1}foo"])
      assert_equal ["{1}foo", [["b", 1.0]]], r.zmpop(["{1}foo", "{1}foo2"])
    end
  end

  def test_bzmpop_with_array_keys
    target_version "7.0" do
      r.zadd("{1}foo", [[0, "a"], [1, "b"]])
      r.zadd("{1}foo2", [[0, "c"], [1, "d"]])

      assert_equal ["{1}foo", [["a", 0.0]]], r.bzmpop(1.0, ["{1}foo"])
      assert_equal ["{1}foo", [["b", 1.0]]], r.bzmpop(1.0, ["{1}foo", "{1}foo2"])
    end
  end

  def test_zmpop_array_keys_on_different_nodes
    target_version "7.0" do
      assert_raises(Redis::Distributed::CannotDistribute) do
        r.zmpop(["foo", "bar"])
      end
    end
  end

  def test_bzmpop_array_keys_on_different_nodes
    target_version "7.0" do
      assert_raises(Redis::Distributed::CannotDistribute) do
        r.bzmpop(1.0, ["foo", "bar"])
      end
    end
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
end

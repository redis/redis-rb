# frozen_string_literal: true

require "helper"

class TestDistributedCommandsOnHyperLogLog < Minitest::Test
  include Helper::Distributed
  include Lint::HyperLogLog

  def test_pfmerge
    assert_raises Redis::Distributed::CannotDistribute do
      super
    end
  end

  def test_pfmerge_array_source_keys
    r.pfadd('{1}foo', 's1')
    r.pfadd('{1}bar', 's2')

    assert_equal true, r.pfmerge('{1}res', ['{1}foo', '{1}bar'])
    assert_equal 2, r.pfcount('{1}res')
  end

  def test_pfmerge_mixed_source_keys
    r.pfadd('{1}foo', 's1')
    r.pfadd('{1}bar', 's2')
    r.pfadd('{1}baz', 's3')

    assert_equal true, r.pfmerge('{1}res', '{1}foo', ['{1}bar', '{1}baz'])
    assert_equal 3, r.pfcount('{1}res')
  end

  def test_pfmerge_array_source_keys_diff_tags
    r.pfadd('{1}foo', 's1')
    r.pfadd('{2}bar', 's2')

    assert_raises Redis::Distributed::CannotDistribute do
      r.pfmerge('{1}res', ['{1}foo', '{2}bar'])
    end
    assert_equal 0, r.pfcount('{1}res')
  end

  def test_pfcount_multiple_keys_diff_nodes
    assert_raises Redis::Distributed::CannotDistribute do
      r.pfadd 'foo', 's1'
      r.pfadd 'bar', 's2'

      assert r.pfcount('res', 'foo', 'bar')
    end
  end
end

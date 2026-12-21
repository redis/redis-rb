# frozen_string_literal: true

require "minitest/autorun"
require "redis-clustering"

# Regression test for cluster subscription error translation (issue #1428).
# Standalone on purpose: this reproduces a topology discovery failure and does not
# need a running Redis Cluster.
class TestClusterSubscriptionErrors < Minitest::Test
  def test_subscribe_initial_setup_error_keeps_cluster_error_class
    redis = Redis::Cluster.new(
      nodes: [{ host: "127.0.0.1", port: 1 }],
      reconnect_attempts: 0,
      timeout: 0.1,
      connect_timeout: 0.1
    )

    assert_raises(Redis::Cluster::InitialSetupError) do
      redis.subscribe("news") { |on| on.subscribe {} }
    end
  ensure
    redis&.close
  end
end

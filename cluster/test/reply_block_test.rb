# frozen_string_literal: true

require "minitest/autorun"
require "redis-clustering"

# Standalone regression test for cluster reply-block fan-out.
# The cluster driver applies reply blocks per node before aggregating.
class TestClusterReplyBlock < Minitest::Test
  class FakeTransaction
    def call_v(_command, &block)
      block ? block.call("OK") : "OK"
    end
  end

  class FakeClient
    def call_v(_command, &block)
      raise "expected a reply block" unless block

      [["master", 1], ["master", 2]].map { |reply| block.call(reply) }
    end

    def multi
      yield FakeTransaction.new
      ["OK"]
    end

    def close
      nil
    end
  end

  def test_call_reply_block_runs_inside_cluster_driver
    redis = Redis::Cluster.new(
      nodes: [{ host: "127.0.0.1", port: 1 }],
      reconnect_attempts: 0,
      timeout: 0.1,
      connect_timeout: 0.1
    )
    redis.instance_variable_set(:@client, FakeClient.new)

    result = redis.call("ROLE", &:first)

    assert_equal ["master", "master"], result,
                 "the driver must apply the reply block per node before aggregating"
  ensure
    redis&.close
  end

  def test_multi_forwards_block_to_cluster_client
    redis = Redis::Cluster.new(
      nodes: [{ host: "127.0.0.1", port: 1 }],
      reconnect_attempts: 0,
      timeout: 0.1,
      connect_timeout: 0.1
    )
    redis.instance_variable_set(:@client, FakeClient.new)

    result = redis.multi do |transaction|
      transaction.set("key", "value")
    end

    assert_equal ["OK"], result,
                 "block-form cluster transactions must forward the caller block"
  ensure
    redis&.close
  end

  def test_multi_raises_cluster_transaction_converter_errors
    redis = Redis::Cluster.new(
      nodes: [{ host: "127.0.0.1", port: 1 }],
      reconnect_attempts: 0,
      timeout: 0.1,
      connect_timeout: 0.1
    )
    redis.instance_variable_set(:@client, FakeClient.new)

    error = assert_raises(RuntimeError) do
      redis.multi do |transaction|
        transaction.call("GET", "key") { raise "decode failed" }
      end
    end

    assert_equal "decode failed", error.message,
                 "cluster transactions must re-raise deferred converter errors"
  ensure
    redis&.close
  end
end

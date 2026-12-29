# frozen_string_literal: true

require "helper"
require_relative "../support/observability_helper"

class SentinelObservabilityTest < Minitest::Test
  include Helper::Sentinel
  include ObservabilityHelper

  def test_errors_carry_the_resolved_node
    wait_for_quorum
    start_metrics
    redis.set("string", "value")

    assert_raises(Redis::WrongTypeError) { redis.lpush("string", 1) }

    point = errors("redis.client.errors.internal" => false).first
    assert_equal "Redis::WrongTypeError", point.attributes["error.type"]
    assert_equal MASTER_PORT.to_i, point.attributes["server.port"]
  end

  def test_create_time_covers_the_node_and_the_sentinel_connections
    wait_for_quorum
    start_metrics
    client = _new_client(otel_config: client_config("role" => "cache"))

    client.ping

    ports = create_times("role" => "cache").map { |point| point.attributes["server.port"] }
    assert_includes ports, MASTER_PORT.to_i
    assert_includes ports, SENTINEL_PORT.to_i
  ensure
    client&.close
  end
end

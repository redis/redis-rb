# frozen_string_literal: true

require "helper"
require_relative "../support/observability_helper"

class TestDistributedObservability < Minitest::Test
  include Helper::Distributed
  include ObservabilityHelper

  def test_node_operations_are_measured_with_the_client_attributes
    start_metrics
    distributed = _new_client(otel_config: client_config("role" => "ring"))
    distributed.set("string", "value")

    assert_raises(Redis::WrongTypeError) { distributed.lpush("string", 1) }

    point = errors("role" => "ring").first
    assert_equal "Redis::WrongTypeError", point.attributes["error.type"]
    assert_equal PORT, point.attributes["server.port"]
    assert_equal 1, create_times("role" => "ring").sum(&:count)
  ensure
    distributed&.close
  end

  def test_optional_metrics_are_recorded_by_the_nodes
    start_metrics(enabled_metric_groups: %i[command pubsub])

    r.set("key", "value")
    r.publish("news", "message")

    assert_equal 1, durations("db.operation.name" => "SET", "server.port" => PORT).sum(&:count)
    assert_equal 1, messages("redis.client.pubsub.channel" => "news").sum(&:value)
  end
end

# frozen_string_literal: true

require "helper"
require_relative "../support/observability_helper"

class TestObservabilityOptionalMetrics < Minitest::Test
  include Helper::Client
  include ObservabilityHelper

  def test_optional_groups_are_off_by_default
    start_metrics

    r.set("key", "value")
    r.publish("channel", "message")
    r.xadd("stream", { "field" => "value" })
    r.xread("stream", "0")

    assert_empty durations
    assert_empty messages
    assert_empty stream_lags
  end

  # db.client.operation.duration

  def test_duration_of_a_command
    start_metrics(enabled_metric_groups: [:command])

    r.set("key", "value")

    assert_equal 1, durations.size
    point = durations.first
    assert_equal 1, point.count
    assert_operator point.sum, :>, 0
    assert_equal "SET", point.attributes["db.operation.name"]
    assert_equal DB.to_s, point.attributes["db.namespace"]
    assert_equal r._client.host, point.attributes["server.address"]
    assert_equal PORT, point.attributes["server.port"]
    assert_equal 0, point.attributes["redis.client.operation.retry_attempts"]
    assert_equal "redis", point.attributes["db.system.name"]
    refute point.attributes.key?("error.type")
  end

  def test_duration_of_a_failed_command_carries_the_error
    start_metrics(enabled_metric_groups: [:command])
    r.set("string", "value")

    assert_raises(Redis::WrongTypeError) { r.lpush("string", 1) }

    point = durations("db.operation.name" => "LPUSH").first
    assert_equal 1, point.count
    assert_equal "Redis::WrongTypeError", point.attributes["error.type"]
    assert_equal "server", point.attributes["redis.client.errors.category"]
    assert_equal "WRONGTYPE", point.attributes["db.response.status_code"]
    refute point.attributes.key?("redis.client.errors.internal")
  end

  def test_duration_of_pipelines_transactions_and_blocking_commands
    start_metrics(enabled_metric_groups: [:command])

    r.pipelined do |pipeline|
      pipeline.set("a", 1)
      pipeline.set("b", 2)
    end
    r.multi { |transaction| transaction.set("c", 3) }
    r.blpop("empty", timeout: LOW_TIMEOUT)

    assert_equal 1, durations("db.operation.name" => "PIPELINE").sum(&:count)
    assert_equal 1, durations("db.operation.name" => "MULTI").sum(&:count)
    assert_equal 1, durations("db.operation.name" => "BLPOP").sum(&:count)
    assert_empty durations("db.operation.name" => "SET")
  end

  def test_duration_covers_retries
    start_metrics(enabled_metric_groups: [:command])
    requests = 0
    ping = lambda do
      requests += 1
      requests == 1 ? nil : "+PONG" # nil closes the connection
    end

    redis_mock({ ping: ping }, reconnect_attempts: 1) { |redis| redis.ping }

    point = durations("db.operation.name" => "PING").first
    assert_equal 1, point.count
    assert_equal 1, point.attributes["redis.client.operation.retry_attempts"]
    refute point.attributes.key?("error.type")
  end

  def test_include_commands_limits_the_duration_to_them
    start_metrics(enabled_metric_groups: %i[command resiliency], include_commands: %w[get pipeline],
                  exclude_commands: ["GET"])
    r.set("string", "value")

    r.get("string")
    r.pipelined { |pipeline| pipeline.get("string") }
    assert_raises(Redis::WrongTypeError) { r.lpush("string", 1) }

    names = durations.map { |point| point.attributes["db.operation.name"] }
    assert_equal %w[GET PIPELINE], names.sort
    # The filters apply to the duration only.
    assert_equal 1, errors.sum(&:value)
  end

  def test_exclude_commands_drops_them_from_the_duration
    start_metrics(enabled_metric_groups: [:command], exclude_commands: [:set, "MULTI"])

    r.set("key", "value")
    r.multi { |transaction| transaction.get("key") }
    r.get("key")

    names = durations.map { |point| point.attributes["db.operation.name"] }
    assert_equal ["GET"], names
  end

  def test_operation_name_is_the_verb_only_for_array_form_calls
    start_metrics(enabled_metric_groups: [:command], exclude_commands: ["GET"])

    r.call([:set, "key", "secret-value"])
    r.call([:get, "key"])
    r.call("ECHO", "secret-value")

    names = durations.map { |point| point.attributes["db.operation.name"] }
    assert_equal %w[ECHO SET], names.sort
  end

  def test_no_operation_name_when_the_verb_is_not_a_command_name
    start_metrics(enabled_metric_groups: [:command])

    assert_raises(Redis::CommandError) { r.call("AUTH secret-password") }

    assert_equal 1, durations.size
    refute durations.first.attributes.key?("db.operation.name")
    refute(durations.first.attributes.values.any? { |value| value.to_s.include?("secret") })
  end

  def test_duration_carries_the_custom_attributes
    start_metrics(enabled_metric_groups: [:command], custom_attributes: { "env" => "test" })
    redis = _new_client(otel_config: client_config("role" => "cache"))

    redis.ping

    assert_equal 1, durations("db.operation.name" => "PING", "env" => "test", "role" => "cache").sum(&:count)
  ensure
    redis&.close
  end

  # redis.client.pubsub.messages

  def test_published_messages
    start_metrics(enabled_metric_groups: [:pubsub])

    r.publish("news", "one")
    r.publish("news", "two")
    r.spublish("shard", "three")

    point = messages("redis.client.pubsub.channel" => "news").first
    assert_equal 2, point.value
    assert_equal "out", point.attributes["redis.client.pubsub.message.direction"]
    assert_equal false, point.attributes["redis.client.pubsub.sharded"]
    assert_equal 1, messages("redis.client.pubsub.channel" => "shard", "redis.client.pubsub.sharded" => true).sum(&:value)
  end

  def test_messages_published_in_a_pipeline_are_not_counted
    start_metrics(enabled_metric_groups: [:pubsub])

    r.pipelined { |pipeline| pipeline.publish("news", "one") }

    assert_empty messages
  end

  def test_received_messages
    start_metrics(enabled_metric_groups: [:pubsub])
    received = []

    subscribe_and_publish(:subscribe, "news", %w[one two]) { |on| on.message { |_, message| received << message } }

    assert_equal %w[one two], received
    incoming = messages("redis.client.pubsub.message.direction" => "in")
    assert_equal 1, incoming.size
    assert_equal 2, incoming.first.value
    assert_equal "news", incoming.first.attributes["redis.client.pubsub.channel"]
    assert_equal false, incoming.first.attributes["redis.client.pubsub.sharded"]
  end

  def test_callback_registered_from_another_callback_is_counted
    start_metrics(enabled_metric_groups: [:pubsub])
    subscribed = Queue.new
    received = []
    subscriber = _new_client
    thread = Thread.new do
      subscriber.subscribe("news") do |on|
        on.subscribe do
          on.message do |_channel, message|
            received << message
            subscriber.unsubscribe
          end
          subscribed << true
        end
      end
    end
    subscribed.pop

    r.publish("news", "one")
    thread.join(5) || flunk("the subscription did not end")

    assert_equal ["one"], received
    assert_equal 1, messages("redis.client.pubsub.message.direction" => "in").sum(&:value)
  ensure
    subscriber&.close
  end

  def test_message_received_through_a_pattern_carries_its_channel
    start_metrics(enabled_metric_groups: [:pubsub])

    subscribe_and_publish(:psubscribe, "news.*", ["one"], channel: "news.sport") do |on|
      on.pmessage { |_pattern, _channel, _message| }
    end

    assert_equal 1, messages("redis.client.pubsub.message.direction" => "in",
                             "redis.client.pubsub.channel" => "news.sport").sum(&:value)
  end

  def test_message_received_on_a_shard_channel_is_sharded
    start_metrics(enabled_metric_groups: [:pubsub])

    subscribe_and_publish(:ssubscribe, "shard", ["one"], publish: :spublish) do |on|
      on.smessage { |_channel, _message| }
    end

    assert_equal 1, messages("redis.client.pubsub.message.direction" => "in",
                             "redis.client.pubsub.sharded" => true).sum(&:value)
  end

  def test_hidden_channel_names
    start_metrics(enabled_metric_groups: [:pubsub], hide_pubsub_channel_names: true)

    r.publish("news", "one")

    assert_equal 1, messages.size
    refute messages.first.attributes.key?("redis.client.pubsub.channel")
  end

  # redis.client.stream.lag

  def test_lag_of_entries_read_from_a_stream
    start_metrics(enabled_metric_groups: [:streaming])
    now = (Time.now.to_f * 1000).to_i
    r.xadd("stream", { "field" => "old" }, id: "#{now - 5000}-0")
    r.xadd("stream", { "field" => "future" }, id: "#{now + 60_000}-0")

    assert_equal 2, r.xread("stream", "0")["stream"].size

    assert_equal 1, stream_lags.size
    point = stream_lags.first
    assert_equal 2, point.count
    assert_in_range 4.5..30.0, point.sum # about 5 seconds for the old entry, 0 for the one from the future
    assert_equal "stream", point.attributes["redis.client.stream.name"]
    refute point.attributes.key?("redis.client.stream.consumer_group")
  end

  def test_lag_of_entries_read_through_a_consumer_group
    start_metrics(enabled_metric_groups: [:streaming])
    r.xadd("stream", { "field" => "value" })
    r.xgroup(:create, "stream", "workers", "0")

    r.xreadgroup("workers", "worker-1", "stream", ">")

    point = stream_lags("redis.client.stream.consumer_group" => "workers").first
    assert_equal 1, point.count
    assert_equal "stream", point.attributes["redis.client.stream.name"]
  end

  def test_nothing_is_recorded_for_an_empty_read_or_a_read_in_a_pipeline
    start_metrics(enabled_metric_groups: [:streaming])
    r.xadd("stream", { "field" => "value" })

    r.xread("stream", "$")
    r.pipelined { |pipeline| pipeline.xread("stream", "0") }

    assert_empty stream_lags
  end

  def test_hidden_stream_names
    start_metrics(enabled_metric_groups: [:streaming], hide_stream_names: true)
    r.xadd("stream", { "field" => "value" })

    r.xread("stream", "0")

    assert_equal 1, stream_lags.size
    refute stream_lags.first.attributes.key?("redis.client.stream.name")
  end

  private

  # Subscribes on a thread, publishes the messages from this one, and returns once all of them
  # were delivered and the subscription has ended.
  def subscribe_and_publish(method, target, payloads, channel: target, publish: :publish)
    subscribed = Queue.new
    remaining = payloads.size
    subscriber = _new_client
    unsubscribe = method.to_s.sub("subscribe", "unsubscribe")
    thread = Thread.new do
      subscriber.public_send(method, target) do |on|
        yield on
        on.public_send(method) { |*| subscribed << true }
        type = { subscribe: "message", psubscribe: "pmessage", ssubscribe: "smessage" }.fetch(method)
        callback = on.callbacks.fetch(type)
        on.callbacks[type] = proc do |*event|
          callback.call(*event)
          subscriber.public_send(unsubscribe) if (remaining -= 1).zero?
        end
      end
    end
    subscribed.pop
    payloads.each { |payload| r.public_send(publish, channel, payload) }
    thread.join(5) || flunk("the subscription did not end")
  ensure
    subscriber&.close
  end
end

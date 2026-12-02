# typed: false
# frozen_string_literal: true

require "logger"
require "stringio"
require "fleet/control/queue_consumer"
require "fleet/registry"
require "support/factories"
require "support/fake_queue_sources"

RSpec.describe Fleet::Control::QueueConsumer do
  let(:agent) { Fleet::Contracts::AgentRef.new(team: "payments", name: "orders") }
  let(:queue) { "https://sqs.us-east-1.amazonaws.com/123456789012/orders" }
  let(:config) { { "type" => "queue", "queue" => queue, "batch_size" => 3, "visibility_timeout" => "40s" } }
  let(:target) do
    described_class::Target.new(agent: agent, index: 2, trigger: Fleet::Schema::QueueTrigger.parse(config),
                                config: config)
  end
  let(:gateway) { instance_double(Fleet::Control::GatewayClient) }
  let(:log) { StringIO.new }
  let(:answers) { {} } # message id => [Delivery or exception, ...]

  define_method(:message) do |id, body: "{}"|
    Fleet::Control::ReceivedMessage.new(id: id, receipt: "r-#{id}", body: body, attributes: { "A" => "1" },
                                        message_attributes: { "m" => "x" })
  end

  define_method(:delivery) do |status, body = {}|
    Fleet::Control::GatewayClient::Delivery.new(status: status, body: body)
  end

  define_method(:consume) do |*batches, &setup|
    source = FakeQueueSources::Scripted.new(batches)
    consumer = described_class.new(target: target, source: source, gateway: gateway, logger: Logger.new(log),
                                   initial_backoff_ms: 1)
    source.consumer = consumer
    setup&.call(source)
    allow(gateway).to receive(:deliver) do |_agent, event|
      answer = answers.fetch(event["message_id"]).shift
      raise answer if answer.is_a?(Exception)

      answer
    end
    consumer.run
    source.calls
  end

  it "names its key after the agent and trigger index" do
    expect(target.key).to eq("fleet-queue:payments/orders:2")
  end

  it "hands each message to the gateway and deletes what it accepted, deduplicated, or refused as invalid" do
    answers.merge!("a" => [delivery(202)], "b" => [delivery(200)], "c" => [delivery(422, "error" => "bad body")])
    calls = consume([message("a"), message("b"), message("c", body: "nope")])
    expect(calls).to eq([[:receive, 3, 10, 40], [:delete, "a"], [:delete, "b"], [:delete, "c"]])
    expect(gateway).to have_received(:deliver).with(
      agent, { "consumer" => "fleet-queue:payments/orders:2", "trigger_index" => 2, "message_id" => "c",
               "body" => "nope", "attributes" => { "A" => "1" }, "message_attributes" => { "m" => "x" } }
    )
    expect(log.string).to include("dropped invalid message c: bad body")
  end

  it "leaves quota refusals and oversized messages for redelivery and the dead-letter queue" do
    answers.merge!("q" => [delivery(503, "error" => "quota_exceeded", "reason" => "daily quota")],
                   "big" => [delivery(413)])
    calls = consume([message("q"), message("big")])
    expect(calls).to eq([[:receive, 3, 10, 40]])
    expect(log.string).to include("q refused (daily quota)", "big is too large")
  end

  it "holds the batch under backpressure and errors, extending its visibility, until the gateway accepts" do
    answers.merge!("a" => [delivery(503, "error" => "max_parallel"), delivery(429), RuntimeError.new("down"),
                           delivery(202)],
                   "b" => [delivery(202)])
    calls = consume([message("a"), message("b")])
    hold = [:visibility, %w[a b], 40]
    expect(calls).to eq([[:receive, 3, 10, 40], hold, hold, hold, [:delete, "a"], [:delete, "b"]])
    expect(log.string).to include("pushed back (HTTP 503) on a", "delivering a failed: RuntimeError: down")
  end

  it "moves on when a held message's receipt expired" do
    answers.merge!("a" => [delivery(404)], "b" => [delivery(202)])
    calls = consume([message("a"), message("b")]) { |source| source.lost = ["a"] }
    expect(calls).to eq([[:receive, 3, 10, 40], [:visibility, %w[a b], 40], [:delete, "b"]])
  end

  it "keeps going when deleting or extending fails, and backs off after a failed receive" do
    answers.merge!("a" => [delivery(429), delivery(202)])
    calls = consume(RuntimeError.new("throttled"), [message("a")]) { |source| source.failing = %i[delete visibility] }
    expect(calls).to eq([[:receive, 3, 10, 40], [:receive, 3, 10, 40], [:visibility, ["a"], 40], [:delete, "a"]])
    expect(log.string).to include("receive failed: RuntimeError: throttled", "deleting a failed",
                                  "extending visibility failed")
  end

  it "hands every undecided message back at once when stopped" do
    source = nil
    allow(gateway).to receive(:deliver) do
      source.consumer.stop
      delivery(503)
    end
    source = FakeQueueSources::Scripted.new([[message("a"), message("b")], []])
    consumer = described_class.new(target: target, source: source, gateway: gateway, logger: Logger.new(log),
                                   initial_backoff_ms: 1)
    source.consumer = consumer
    consumer.run
    expect(source.calls).to eq([[:receive, 3, 10, 40], [:visibility, %w[a b], 0]])
    expect(consumer.stopped?).to be(true)
  end

  it "logs a failed hand-back" do
    allow(gateway).to receive(:deliver).and_return(delivery(503))
    source = FakeQueueSources::Scripted.new([[message("a")], []])
    source.failing = [:visibility]
    consumer = described_class.new(target: target, source: source, gateway: gateway, logger: Logger.new(log))
    source.consumer = consumer
    consumer.stop
    consumer.send(:process, [message("a")])
    expect(log.string).to include("handing back 1 messages failed")
  end

  it "doubles its backoff up to half the visibility timeout" do
    consumer = described_class.new(target: target, source: FakeQueueSources::Scripted.new([]), gateway: gateway,
                                   logger: Logger.new(log), initial_backoff_ms: 8_000)
    consumer.stop
    3.times { consumer.send(:pause) }
    expect(consumer.instance_variable_get(:@backoff_ms)).to eq(20_000)
  end

  describe ".targets" do
    it "lists the queue triggers of every active version and skips malformed ones" do
      store = Fleet::Registry::MemoryStore.new
      triggers = [{ "type" => "api" }, config, { "type" => "queue" }, { "type" => "queue", "queue" => queue,
                                                                        "visibility_timeout" => "soon" }]
      store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                     team: "payments", name: "orders", bundle_hash: "sha256:1", bundle_uri: "x",
                                     plan: Factories.run_plan, triggers: triggers, created_at: "2026-11-01T00:00:00Z"
                                   ))
      targets = described_class.targets(store)
      expect(targets.map { |t| [t.key, t.trigger.queue, t.config] })
        .to eq([["fleet-queue:payments/orders:1", queue, config]])
    end
  end
end

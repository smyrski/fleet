# typed: false
# frozen_string_literal: true

require "logger"
require "stringio"
require "fleet/control/queue_consumers"
require "support/factories"
require "support/fake_queue_sources"

RSpec.describe Fleet::Control::QueueConsumers do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:log) { StringIO.new }
  let(:gateway) { instance_double(Fleet::Control::GatewayClient) }
  let(:built) { [] }
  let(:supervisors) { [] }
  let(:queue) { "https://sqs.us-east-1.amazonaws.com/123456789012/orders" }
  let(:factory) do
    lambda do |target|
      built << target.key
      consumer(target)
    end
  end

  after { supervisors.each(&:stop) }

  define_method(:consumer) do |target, source = FakeQueueSources::Idle.new|
    Fleet::Control::QueueConsumer.new(target: target, source: source, gateway: gateway, logger: Logger.new(log))
  end

  define_method(:deploy) do |name, triggers|
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: name, bundle_hash: "sha256:#{triggers.hash}",
                                   bundle_uri: "x", plan: Factories.run_plan, triggers: triggers,
                                   created_at: "2026-11-01T00:00:00Z"
                                 ))
  end

  define_method(:supervisor) do |factory: self.factory, stop_timeout_ms: 2_000|
    described_class.new(store: store, factory: factory, logger: Logger.new(log), stop_timeout_ms: stop_timeout_ms,
                        sync_interval_ms: 10).tap { |s| supervisors << s }
  end

  define_method(:trigger) { |extra = {}| { "type" => "queue", "queue" => queue }.merge(extra) }

  # Polls briefly for something a background thread does.
  define_method(:wait_until) do |&condition|
    200.times do
      return if condition.call

      sleep 0.01
    end
    raise "timed out"
  end

  it "starts a consumer per queue trigger, keeps it while unchanged, and restarts or stops it as triggers change" do
    deploy("orders", [{ "type" => "api" }, trigger])
    deploy("refunds", [trigger])
    consumers = supervisor
    consumers.sync
    expect(consumers.keys).to contain_exactly("fleet-queue:payments/orders:1", "fleet-queue:payments/refunds:0")
    consumers.sync
    expect(built.size).to eq(2)

    deploy("orders", [{ "type" => "api" }, trigger("batch_size" => 2)])
    deploy("refunds", [{ "type" => "api" }])
    consumers.sync
    expect(consumers.keys).to eq(["fleet-queue:payments/orders:1"])
    expect(built).to eq(["fleet-queue:payments/orders:1", "fleet-queue:payments/refunds:0",
                         "fleet-queue:payments/orders:1"])
    expect(log.string).to include("queue fleet-queue:payments/refunds:0: stopped",
                                  "queue fleet-queue:payments/orders:1: consuming #{queue}")
  end

  it "restarts a consumer whose thread died" do
    deploy("orders", [trigger])
    dying = instance_double(Fleet::Control::QueueConsumer, stop: nil)
    allow(dying).to receive(:run).and_raise(RuntimeError, "boom")
    replacements = [dying]
    consumers = supervisor(factory: lambda { |target|
      built << target.key
      replacements.shift || consumer(target)
    })
    consumers.sync
    wait_until { log.string.include?("consumer stopped: RuntimeError: boom") }
    consumers.sync
    expect(built.size).to eq(2) # the dying consumer, then its replacement
    expect(consumers.keys).to eq(["fleet-queue:payments/orders:0"])
  end

  it "logs a consumer it cannot build and a sync that fails, and tries again on the next sync" do
    deploy("orders", [trigger])
    consumers = supervisor(factory: ->(_target) { raise ArgumentError, "no AWS credentials" })
    consumers.sync
    expect(consumers.keys).to eq([])
    allow(store).to receive(:active_agent_versions).and_raise(RuntimeError, "registry down")
    consumers.sync
    expect(log.string).to include("fleet-queue:payments/orders:0: cannot start: ArgumentError: no AWS credentials",
                                  "queue consumers: sync failed: RuntimeError: registry down")
  end

  it "syncs in the background until stopped, then stops every consumer" do
    syncs = 0
    allow(store).to receive(:active_agent_versions).and_wrap_original do |original|
      syncs += 1
      original.call
    end
    consumers = supervisor
    consumers.start
    wait_until { syncs.positive? }
    deploy("orders", [trigger]) # picked up by a later sync
    wait_until { consumers.keys.any? }
    consumers.stop
    expect(consumers.keys).to eq([])
    expect(log.string).to include("queue fleet-queue:payments/orders:0: stopped")
  end

  it "kills a consumer that does not stop in time" do
    deploy("orders", [trigger])
    receiving = Thread::Queue.new
    consumers = supervisor(factory: ->(target) { consumer(target, FakeQueueSources::Idle.new(stuck: receiving)) },
                           stop_timeout_ms: 20)
    consumers.sync
    receiving.pop
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
    consumers.stop
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started).to be < 2_000
  end
end

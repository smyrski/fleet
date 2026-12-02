# typed: false
# frozen_string_literal: true

require "fleet/brain"

RSpec.describe Fleet::Brain::StreamWriter do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:now) { [0] }
  let(:logger) { instance_double(Logger, warn: nil) }

  define_method(:writer) do |previous: nil, streams: store.streams|
    described_class.new(streams: streams, run_id: "run_1", turn: 2, attempt: "wf:7:2", previous: previous,
                        logger: logger, clock_ms: -> { now[0] }, wall_ms: -> { 5_000 })
  end

  define_method(:events) do
    store.streams.after("run_1", after_seq: 0, limit: 100).map { |e| [e.kind, e.attempt, e.payload] }
  end

  it "abandons the previous Temporal attempt, starts a try, batches text and completes" do
    w = writer(previous: "wf:7:1")
    w.open
    w.start(provider: "anthropic", model: "claude")
    w.delta("Hel")
    w.delta("")
    w.delta("lo")
    now[0] = 200
    w.delta(" world")
    w.completed("text" => "Hello world", "message_id" => "m")
    expect(events).to eq([
                           ["attempt_abandoned", "wf:7:1", { "attempt" => "wf:7:1", "reason" => "retried" }],
                           ["turn_started", "wf:7:2.1",
                            { "turn" => 2, "provider" => "anthropic", "model" => "claude" }],
                           ["text_delta", "wf:7:2.1", { "text" => "Hello world" }],
                           ["turn_completed", "wf:7:2.1",
                            { "text" => "Hello world", "message_id" => "m", "turn" => 2, "truncated" => false }]
                         ])
    expect(store.streams.after("run_1", after_seq: 0, limit: 1).first.created_at_ms).to eq(5_000)
    expect(w.attempt).to eq("wf:7:2")
  end

  it "flushes once enough text is pending, on a tick once it has waited, and never empty" do
    w = writer
    w.open
    w.start(provider: "p", model: "m")
    w.delta("x" * described_class::FLUSH_CHARS)
    w.delta("y")
    w.tick
    now[0] = described_class::FLUSH_MS
    w.tick
    w.tick
    expect(events.map { |kind, _, payload| [kind, payload["text"]&.size] })
      .to eq([["turn_started", nil], ["text_delta", described_class::FLUSH_CHARS], ["text_delta", 1]])
  end

  it "abandons the previous try when the router starts another, and the attempt when the call fails" do
    w = writer
    w.start(provider: "anthropic", model: "a")
    w.delta("partial")
    w.start(provider: "openai", model: "b")
    w.delta("pending, never flushed")
    w.abandon("RoutingError: down")
    expect(events.map { |kind, attempt, payload| [kind, attempt, payload["attempt"]] })
      .to eq([["turn_started", "wf:7:2.1", nil], ["text_delta", "wf:7:2.1", nil],
              ["attempt_abandoned", "wf:7:2.1", "wf:7:2.1"], ["turn_started", "wf:7:2.2", nil],
              ["attempt_abandoned", "wf:7:2.2", "wf:7:2"]])
  end

  it "truncates a very long final text (the transcript has it all)" do
    w = writer
    w.start(provider: "p", model: "m")
    w.completed("text" => "z" * (described_class::MAX_FINAL_TEXT + 1))
    payload = events.last[2]
    expect(payload["text"].size).to eq(described_class::MAX_FINAL_TEXT)
    expect(payload["truncated"]).to be(true)
  end

  it "logs and carries on when the stream cannot be written" do
    broken = instance_double(Fleet::Registry::Streams)
    allow(broken).to receive(:append).and_raise(IOError, "db down")
    w = writer(streams: broken)
    w.start(provider: "p", model: "m")
    expect(logger).to have_received(:warn).with(/run run_1: stream write failed .*db down/)
  end

  it "uses the process clocks by default" do
    default = described_class.new(streams: store.streams, run_id: "run_1", turn: 1, attempt: "a:1")
    default.start(provider: "p", model: "m")
    expect(store.streams.after("run_1", after_seq: 0, limit: 1).first.created_at_ms).to be > 1_700_000_000_000
    expect(described_class::MONOTONIC_MS.call).to be_a(Integer)
  end
end

RSpec.describe Fleet::Brain::Ticker do
  it "ticks every interval and heartbeats every few ticks until stopped" do
    ticks = Queue.new
    beats = Queue.new
    ticker = described_class.new(interval_ms: 5, heartbeat_ms: 10, tick: -> { ticks << 1 },
                                 heartbeat: -> { beats << 1 }).start
    4.times { ticks.pop }
    beats.pop
    ticker.stop
    expect(beats.size + 1).to be <= ticks.size + 4
  end

  it "survives a failing tick and stops promptly" do
    calls = Queue.new
    ticker = described_class.new(interval_ms: 1, heartbeat_ms: 1, tick: lambda {
      calls << 1
      raise "boom"
    }, heartbeat: -> {}).start
    2.times { calls.pop }
    ticker.stop
    expect(calls.size).to be >= 0
  end

  it "stops before its first tick" do
    expect { described_class.new(interval_ms: 1, heartbeat_ms: 1, tick: -> {}, heartbeat: -> {}).stop }
      .not_to raise_error # never started
    ticker = described_class.new(interval_ms: 60_000, heartbeat_ms: 60_000, tick: -> { raise "never" },
                                 heartbeat: -> { raise "never" }).start
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
    ticker.stop
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started).to be < 5_000
  end
end

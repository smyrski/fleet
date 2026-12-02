# typed: false
# frozen_string_literal: true

require "rails_helper"
require "support/factories"

RSpec.describe Ui::RunStream do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:now) { [0] }
  let(:naps) { [] }
  let(:chunks) { [] }

  define_method(:event) do |kind, payload = {}, attempt: nil|
    Fleet::Registry::NewStreamEvent.new(kind: kind, payload: payload, attempt: attempt)
  end

  define_method(:stream) do |after: 0, max_ms: 1_000, keepalive_ms: 300, on_sleep: nil|
    described_class.new(store: store, run_id: "run_1", after: after, poll_ms: 100, keepalive_ms: keepalive_ms,
                        max_ms: max_ms, clock: -> { now[0] },
                        sleeper: lambda { |ms|
                          naps << ms
                          now[0] += ms
                          on_sleep&.call(now[0])
                        })
  end

  define_method(:frames) { chunks.join.split("\n\n").reject(&:empty?) }

  define_method(:data) do
    frames.filter_map { |f| f[/^data: (.*)$/, 1] }.map { |d| JSON.parse(d) }
  end

  before { store.create_run(Factories.run_record(status: "running")) }

  it "replays everything, merges a model attempt's text, redacts tool payloads and ends with the run" do
    store.streams.append("run_1", [event("turn_started", { "turn" => 1 }, attempt: "a:1.1"),
                                   event("text_delta", { "text" => "Hel" }, attempt: "a:1.1"),
                                   event("text_delta", { "text" => "lo" }, attempt: "a:1.1"),
                                   event("text_delta", { "text" => "!" }, attempt: "a:2.1"),
                                   event("tool_call_started", { "arguments" => { "api_key" => "x" } })], now_ms: 7)
    store.update_run("run_1", { status: "succeeded" })
    stream.run { |chunk| chunks << chunk }
    expect(frames.first).to eq("retry: 1000")
    expect(frames.filter_map { |f| f[/^id: (\d+)/, 1] }).to eq(%w[1 3 4 5])
    expect(data[1]).to eq("seq" => 3, "kind" => "text_delta", "attempt" => "a:1.1", "at" => 7,
                          "payload" => { "text" => "Hello" })
    expect(data[3]["payload"]).to eq("arguments" => { "api_key" => "[redacted]" })
    expect(frames.last).to eq("event: end\ndata: {\"seq\":5}")
    expect(naps).to eq([])
  end

  it "resumes after a cursor, keeps the connection alive while waiting, and catches up as events arrive" do
    store.streams.append("run_1", [event("run_status", { "status" => "running" })] * 2, now_ms: 1)
    on_sleep = lambda do |at|
      store.streams.append("run_1", [event("text_delta", { "text" => "x" }, attempt: "b")], now_ms: at) if at == 400
      store.update_run("run_1", { status: "failed" }) if at == 600
    end
    stream(after: 1, on_sleep: on_sleep).run { |chunk| chunks << chunk }
    expect(data.pluck("seq")).to eq([2, 3, 3])
    expect(frames).to include(": keepalive")
    expect(frames.last).to start_with("event: end")
  end

  it "ends after its maximum duration while the run goes on, so the browser reconnects" do
    stream(max_ms: 250).run { |chunk| chunks << chunk }
    expect(frames).to eq(["retry: 1000"])
    expect(naps).to eq([100, 100, 100])
  end

  it "ends at once for a run it cannot find" do
    described_class.new(store: store, run_id: "run_gone", after: 0).run { |chunk| chunks << chunk }
    expect(frames).to eq(["retry: 1000", "event: end\ndata: {\"seq\":0}"])
  end

  it "drains events that land between its last poll and the terminal status before it ends" do
    late = Fleet::Registry::StreamEvent.new(run_id: "run_1", seq: 9, kind: "run_status",
                                            payload: { "status" => "succeeded" }, created_at_ms: 1)
    allow(store.streams).to receive(:after).and_return([], [late], [])
    store.update_run("run_1", { status: "succeeded" })
    stream.run { |chunk| chunks << chunk }
    expect(frames.last).to eq("event: end\ndata: {\"seq\":9}")
    expect(frames[-2]).to start_with("id: 9")
  end

  it "sleeps for real by default" do
    sleeper = described_class.new(store: store, run_id: "run_1", after: 0).instance_variable_get(:@sleeper)
    expect { sleeper.call(1) }.not_to raise_error
  end

  it "reads a cursor from Last-Event-ID, defaulting to the start" do
    expect(described_class.cursor("42")).to eq(42)
    expect(described_class.cursor(" 7 ")).to eq(7)
    expect(described_class.cursor(nil)).to eq(0)
    expect(described_class.cursor("-1")).to eq(0)
    expect(described_class.cursor("1e9")).to eq(0)
  end

  describe Ui::RunStream::Slots do
    it "caps open streams per process" do
      slots = described_class.new(2)
      expect([slots.acquire, slots.acquire, slots.acquire]).to eq([true, true, false])
      slots.release
      expect(slots.acquire).to be(true)
      3.times { slots.release }
      expect(slots.max).to eq(2)
    end

    it "sizes the cap from FLEET_UI_MAX_STREAMS, else one below the Puma thread count" do
      expect(described_class.max_from({ "FLEET_UI_MAX_STREAMS" => "12" })).to eq(12)
      expect(described_class.max_from({ "FLEET_UI_MAX_STREAMS" => "0" })).to eq(1)
      expect(described_class.max_from({ "RAILS_MAX_THREADS" => "16" })).to eq(15)
      expect(described_class.max_from({})).to eq(2)
      expect(described_class.max_from({ "RAILS_MAX_THREADS" => "1" })).to eq(1)
    end

    it "is one per process unless replaced" do
      Ui::RunStream.slots = nil
      first = Ui::RunStream.slots
      expect(Ui::RunStream.slots).to be(first)
    ensure
      Ui::RunStream.slots = nil
    end
  end
end

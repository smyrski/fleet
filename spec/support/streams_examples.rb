# typed: false
# frozen_string_literal: true

require "fleet"
require "support/factories"

# Behavioral contract of Fleet::Registry::Streams (store.streams) for every store. The host
# group defines `store`.
RSpec.shared_examples "registry streams" do
  let(:streams) { store.streams }

  define_method(:event) do |kind = "text_delta", text: "x", key: nil, attempt: "wf:1:1.1"|
    Fleet::Registry::NewStreamEvent.new(kind: kind, payload: { "text" => text }, attempt: attempt, dedupe_key: key)
  end

  it "appends events per run with consecutive seqs and reads them back after a cursor" do
    first = streams.append("run_a", [event(text: "a"), event(text: "b")], now_ms: 1_000)
    streams.append("run_b", [event(text: "other")], now_ms: 1_000)
    second = streams.append("run_a", [event("turn_completed", text: "ab", attempt: nil)], now_ms: 2_000)
    expect(first.map(&:seq)).to eq([1, 2])
    expect(second.map(&:seq)).to eq([3])
    expect(streams.append("run_a", [], now_ms: 3_000)).to eq([])

    all = streams.after("run_a", after_seq: 0, limit: 10)
    expect(all.map { |e| [e.seq, e.kind, e.attempt, e.payload["text"], e.created_at_ms] })
      .to eq([[1, "text_delta", "wf:1:1.1", "a", 1_000], [2, "text_delta", "wf:1:1.1", "b", 1_000],
              [3, "turn_completed", nil, "ab", 2_000]])
    expect(streams.after("run_a", after_seq: 1, limit: 1).map(&:seq)).to eq([2])
    expect(streams.after("run_b", after_seq: 0, limit: 10).map(&:seq)).to eq([1])
    expect(streams.after("run_none", after_seq: 0, limit: 10)).to eq([])
  end

  it "skips events whose dedupe key the run already has, within a batch too" do
    streams.append("run_a", [event(key: "k1"), event(key: "k1"), event(key: nil)], now_ms: 1)
    again = streams.append("run_a", [event(key: "k1"), event(key: "k2")], now_ms: 2)
    expect(again.map(&:seq)).to eq([3])
    expect(streams.append("run_a", [event(key: "k2")], now_ms: 3)).to eq([])
    expect(streams.append("run_b", [event(key: "k1")], now_ms: 3).map(&:seq)).to eq([1])
    expect(streams.after("run_a", after_seq: 0, limit: 10).map(&:seq)).to eq([1, 2, 3])
  end

  it "prunes the stream rows of runs finished at or before a time, in bounded batches" do
    store.create_run(Factories.run_record(run_id: "done_1", status: "succeeded"))
    store.update_run("done_1", { finished_at: "2026-10-01T00:00:00Z" })
    store.create_run(Factories.run_record(run_id: "done_2", status: "failed"))
    store.update_run("done_2", { finished_at: "2026-10-01T00:00:00Z" })
    store.create_run(Factories.run_record(run_id: "later", status: "succeeded"))
    store.update_run("later", { finished_at: "2026-10-30T00:00:00Z" })
    store.create_run(Factories.run_record(run_id: "live", status: "running"))
    %w[done_1 done_2 later live ghost].each { |id| streams.append(id, [event, event], now_ms: 1) }

    expect(streams.prune(finished_before: "2026-10-02T00:00:00Z", limit: 3)).to eq(3)
    expect(streams.prune(finished_before: "2026-10-02T00:00:00Z", limit: 3)).to eq(1)
    expect(streams.prune(finished_before: "2026-10-02T00:00:00Z", limit: 3)).to eq(0)
    expect(streams.after("done_1", after_seq: 0, limit: 10) + streams.after("done_2", after_seq: 0, limit: 10))
      .to be_empty
    expect(streams.after("later", after_seq: 0, limit: 10).size).to eq(2)
    expect(streams.after("live", after_seq: 0, limit: 10).size).to eq(2)
    expect(streams.after("ghost", after_seq: 0, limit: 10).size).to eq(2) # no run row: kept
  end

  it "versions findings per run, idempotently on the call's key" do
    first = streams.record_findings(run_id: "run_a", idempotency_key: "run_a:1:t1", findings: { "status" => "a" },
                                    turn: 1, tool_call_id: "t1", created_at: "2026-11-13T00:00:00Z")
    retried = streams.record_findings(run_id: "run_a", idempotency_key: "run_a:1:t1",
                                      findings: { "status" => "changed" }, turn: 1, tool_call_id: "t1",
                                      created_at: "2026-11-13T00:00:09Z")
    second = streams.record_findings(run_id: "run_a", idempotency_key: "run_a:2:t2", findings: { "status" => "b" },
                                     turn: 2, tool_call_id: nil, created_at: "2026-11-13T00:01:00Z")
    streams.record_findings(run_id: "run_b", idempotency_key: "run_b:1:t1", findings: { "status" => "c" },
                            turn: 1, tool_call_id: "t1", created_at: "2026-11-13T00:02:00Z")
    expect([first.version, retried.version, second.version]).to eq([1, 1, 2])
    expect(retried.findings).to eq("status" => "a")
    expect(streams.findings("run_a").map { |r| [r.version, r.findings["status"], r.tool_call_id] })
      .to eq([[1, "a", "t1"], [2, "b", nil]])
    expect(streams.findings("run_none")).to eq([])
    latest = streams.latest_findings(%w[run_a run_b run_none])
    expect(latest.transform_values(&:version)).to eq("run_a" => 2, "run_b" => 1)
    expect(latest["run_a"].to_h).to include("turn" => 2, "created_at" => "2026-11-13T00:01:00Z")
    expect(streams.latest_findings([])).to eq({})
  end
end

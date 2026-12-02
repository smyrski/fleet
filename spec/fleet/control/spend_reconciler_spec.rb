# typed: false
# frozen_string_literal: true

require "fleet/control/spend_reconciler"
require "support/factories"

RSpec.describe Fleet::Control::SpendReconciler do
  subject(:reconciler) { described_class.new(store: store, clock: clock, delay_ms: 600_000, batch: 2) }

  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:clock) { -> { Time.utc(2026, 11, 9, 12) } }
  let(:agent) { Factories.agent_ref }

  define_method(:run) do |id, status: "succeeded", finished_at: "2026-11-09T11:00:00Z", spend: 0, parent: nil|
    lineage = Fleet::Contracts::Lineage.new(root_run_id: parent ? "root" : id, parent_run_id: parent,
                                            depth: parent ? 1 : 0)
    store.create_run(Factories.run_record(run_id: id, status: status, lineage: lineage,
                                          started_at: "2026-11-09T10:00:00Z"))
    store.update_run(id, { finished_at: finished_at, spend_usd_micros: spend })
  end

  define_method(:cost) do |id, micros, root: id|
    store.record_cost(Fleet::Registry::CostRecord.new(run_id: id, turn: 1, agent: agent, root_run_id: root,
                                                      provider: "anthropic", model: "m", cost_usd_micros: micros,
                                                      usage: Fleet::Contracts::Usage.new, created_at: "x"))
  end

  define_method(:reserve) do |id|
    store.reserve_quota(agent: agent, run_id: id, amount_usd_micros: 5_000_000, daily_cap_micros: nil,
                        monthly_cap_micros: nil, now: "2026-11-09T10:00:00Z")
  end

  it "corrects a closed run whose row differs from the ledger, re-settles its quota and audits both figures" do
    run("root", spend: 400_000) # a collect failure counted the child at its 400_000 reservation
    run("child", parent: "root", spend: 150_000)
    cost("root", 100_000)
    cost("child", 150_000, root: "root")
    reserve("root")
    store.settle_quota(run_id: "root", actual_usd_micros: 400_000)

    expect(reconciler.reconcile(store.get_run("root"))).to be(true)
    expect(store.get_run("root").spend_usd_micros).to eq(250_000)
    expect(store.quota_usage(agent: agent, now: "2026-11-09T12:00:00Z").daily_usd_micros).to eq(250_000)
    audit = store.audit_for_run("root").find { |e| e.kind == "reaper.spend_reconciled" }
    expect(audit.to_h).to include("actor" => "reaper",
                                  "detail" => { "run_spend_usd_micros" => 400_000, "ledger_spend_usd_micros" => 250_000,
                                                "quota_settled" => true })
    expect(reconciler.reconcile(store.get_run("root"))).to be(false) # once it agrees, nothing to do
    expect(reconciler.reconcile(store.get_run("child"))).to be(false)
  end

  it "reconciles the closed ancestors of a run, nearest first, and skips active ones" do
    run("root", spend: 0)
    run("mid", parent: "root", status: "running", spend: 0)
    run("leaf", parent: "mid", spend: 0)
    cost("leaf", 70_000, root: "root")
    expect(reconciler.ancestors(store.get_run("leaf"))).to eq(["root"])
    expect(store.get_run("mid").spend_usd_micros).to eq(0)
    expect(reconciler.ancestors(store.get_run("root"))).to eq([])
  end

  it "pages through runs finished before the delay, a day back at first, and keeps its cursor" do
    run("old", finished_at: "2026-11-07T11:00:00Z", spend: 1) # older than the first lookback
    run("a", finished_at: "2026-11-09T10:00:00Z", spend: 5)
    run("b", finished_at: "2026-11-09T11:00:00Z")
    run("c", finished_at: "2026-11-09T11:30:00Z", spend: 9)
    run("recent", finished_at: "2026-11-09T11:55:00Z", spend: 3) # inside the 10 minute delay
    errors = {}
    expect(reconciler.sweep(errors: errors)).to eq(["a"])
    expect(store.get_cursor("reaper:finished_runs").value).to eq('["2026-11-09T11:00:00Z","b"]')
    expect(reconciler.sweep(errors: errors)).to eq(["c"])
    expect(reconciler.sweep(errors: errors)).to eq([])
    expect(store.get_cursor("reaper:finished_runs").value).to eq('["2026-11-09T11:30:00Z","c"]')
    expect(store.get_run("old").spend_usd_micros).to eq(1)
    expect(store.get_run("recent").spend_usd_micros).to eq(3)
    expect(errors).to eq({})
  end

  it "records a failure for one run and moves on, and restarts from the beginning on an unreadable cursor" do
    run("a", finished_at: "2026-11-09T10:00:00Z", spend: 5)
    run("b", finished_at: "2026-11-09T10:30:00Z", spend: 5)
    store.put_cursor(Fleet::Registry::CursorRecord.new(key: "reaper:finished_runs", value: "{", updated_at: "x"),
                     expected_version: nil)
    allow(store).to receive(:spend_for_run).and_call_original
    allow(store).to receive(:spend_for_run).with("a").and_raise("ledger down")
    errors = {}
    expect(reconciler.sweep(errors: errors)).to eq(["b"])
    expect(errors).to eq("a" => "RuntimeError: ledger down")
    store.put_cursor(Fleet::Registry::CursorRecord.new(key: "reaper:finished_runs", value: "[1,2]", updated_at: "x"),
                     expected_version: 1)
    expect(reconciler.sweep(errors: {})).to eq([]) # from the start again; b already agrees
  end
end

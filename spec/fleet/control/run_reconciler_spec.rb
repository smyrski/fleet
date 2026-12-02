# typed: false
# frozen_string_literal: true

require "fleet/control/run_reconciler"
require "support/factories"

RSpec.describe Fleet::Control::RunReconciler do
  subject(:reconciler) do
    described_class.new(store: store, workflows: workflows, teardown: teardown, spend: spend, clock: clock,
                        pending_grace_ms: 600_000, batch: batch)
  end

  let(:batch) { 50 }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:workflows) { typed_double(Fleet::Control::WorkflowProbe) }
  let(:teardown) { typed_double(Fleet::Control::RunTeardown, call: false) }
  let(:spend) { Fleet::Control::SpendReconciler.new(store: store, clock: clock, delay_ms: 0) }
  let(:clock) { -> { Time.utc(2026, 11, 9, 12) } }
  let(:agent) { Factories.agent_ref }
  let(:tally) { described_class::Tally.new }

  # `row` overrides the run record's fields (status, started_at, workflow_id, workflow_namespace).
  define_method(:run) do |id, parent: nil, **row|
    lineage = Fleet::Contracts::Lineage.new(root_run_id: parent ? "root" : id, parent_run_id: parent,
                                            depth: parent ? 1 : 0)
    defaults = { status: "running", started_at: "2026-11-09T11:00:00Z", workflow_id: "wf-#{id}" }
    store.create_run(Factories.run_record(run_id: id, lineage: lineage, trigger_id: "evt_#{id}", **defaults, **row))
  end

  define_method(:workflow) do |id, status, owner = nil, namespace: nil, closed_as: nil|
    state = Fleet::Control::WorkflowProbe::State.new(status: status, run_id: owner, closed_as: closed_as)
    allow(workflows).to receive(:state).with(id, namespace: namespace).and_return(state)
  end

  define_method(:audit) { |id, kind| store.audit_for_run(id).find { |e| e.kind == kind } }

  it "closes an open run whose workflow was terminated, tears it down and audits how it ended" do
    run("child", status: "waiting_approval", workflow_namespace: "default")
    workflow("wf-child", "closed", "child", namespace: "default", closed_as: "terminated")
    allow(teardown).to receive(:call).with("child").and_return(true)
    reconciler.sweep(tally)

    expect([tally.checked, tally.closed, tally.swept, tally.settled, tally.released, tally.errors])
      .to eq([1, ["child"], ["child"], [], [], {}])
    child = store.get_run("child")
    expect([child.status, child.finished_at]).to eq(["failed", "2026-11-09T12:00:00Z"])
    expect(child.outcome.summary).to eq("orphaned: workflow wf-child closed without finishing the run")
    expect(audit("child", "reaper.closed_orphan").to_h).to include(
      "actor" => "reaper",
      "detail" => { "status" => "failed", "reason" => "orphaned: workflow wf-child closed without finishing the run",
                    "from_status" => "waiting_approval", "workflow_id" => "wf-child",
                    "workflow_status" => "terminated", "spend_usd_micros" => 0, "quota_settled" => false,
                    "receipt_released" => false }
    )
  end

  it "judges open and pending runs by their workflow, and leaves running and uncheckable ones alone" do
    run("missing")
    run("reused")
    run("mine")
    run("unowned")
    run("elsewhere", workflow_namespace: "fleet-test-ephemeral-1")
    run("nameless", workflow_id: nil)
    run("loser", status: "pending")
    run("young", status: "pending", started_at: "2026-11-09T11:55:00Z") # inside the grace
    workflow("wf-missing", "missing")
    workflow("wf-reused", "running", "later")
    workflow("wf-mine", "running", "mine")
    workflow("wf-unowned", "running")
    workflow("wf-elsewhere", "unknown", namespace: "fleet-test-ephemeral-1")
    workflow("wf-loser", "running", "winner")
    reconciler.sweep(tally)

    expect(tally.closed).to contain_exactly("missing", "reused", "loser")
    statuses = %w[missing reused mine unowned elsewhere nameless loser young].map { |id| store.get_run(id).status }
    expect(statuses).to eq(%w[failed failed running running running running canceled pending])
    expect(store.get_run("missing").outcome.summary).to eq("orphaned: workflow wf-missing does not exist")
    expect(store.get_run("reused").outcome.summary).to eq("orphaned: workflow wf-reused now runs later")
    expect(store.get_run("loser").outcome.summary).to eq("orphaned: duplicate of winner (workflow wf-loser)")
    expect(audit("loser", "reaper.closed_pending").detail).to include("from_status" => "pending",
                                                                      "workflow_status" => "running")
    expect(workflows).not_to have_received(:state).with("wf-young", namespace: nil)
  end

  it "leaves a pending run open while a re-sent copy of its event restarted it within the grace" do
    now_ms = Time.utc(2026, 11, 9, 12).to_i * 1000
    record = Factories.run_record(run_id: "kicked", trigger_id: "evt_kicked", status: "pending",
                                  started_at: "2026-11-09T11:00:00Z", workflow_id: "wf-kicked")
    store.admit_run(record, max_parallel: 5, now_ms: now_ms - 3_600_000, window_ms: 86_400_000)
    lease = store.redeliver(event_id: "evt_kicked", workflow_id: "wf-kicked", now_ms: now_ms - 600_000 + 1,
                            window_ms: 86_400_000, lease_ms: 30_000)
    expect(lease.status).to eq("restart")
    workflow("wf-kicked", "missing") # asked before the restart's start landed
    reconciler.sweep(tally)
    expect(tally.closed).to eq([])
    expect(store.get_run("kicked").status).to eq("pending")

    later = described_class.new(store: store, workflows: workflows, teardown: teardown, spend: spend,
                                clock: -> { Time.utc(2026, 11, 9, 12, 0, 1) }, pending_grace_ms: 600_000)
    later.sweep(tally) # the restart's grace is over and the workflow is still missing
    expect(tally.closed).to eq(["kicked"])
    expect(tally.released).to eq(["kicked"])
  end

  it "falls back to the gateway's audit for the workflow of an older row" do
    run("old", workflow_id: nil)
    run("odd", workflow_id: nil)
    store.record_audit(Fleet::Registry::AuditEvent.new(run_id: "old", kind: "trigger_accepted", created_at: "x",
                                                       detail: { "workflow_id" => "wf-audited" }))
    store.record_audit(Fleet::Registry::AuditEvent.new(run_id: "odd", kind: "trigger_accepted", created_at: "x",
                                                       detail: { "workflow_id" => 7 }))
    workflow("wf-audited", "closed")
    reconciler.sweep(tally)
    expect(tally.closed).to eq(["old"])
    expect(audit("old", "reaper.closed_orphan").detail["workflow_status"]).to eq("closed")
  end

  it "settles a closed child's root once its spend lands, and counts nothing for a run another reaper closed" do
    run("root", status: "succeeded", workflow_id: "wf-root")
    store.reserve_quota(agent: agent, run_id: "root", amount_usd_micros: 5_000_000, daily_cap_micros: nil,
                        monthly_cap_micros: nil, now: "2026-11-09T11:00:00Z")
    store.settle_quota(run_id: "root", actual_usd_micros: 0)
    run("child", parent: "root")
    store.record_cost(Fleet::Registry::CostRecord.new(run_id: "child", turn: 1, agent: agent, root_run_id: "root",
                                                      provider: "anthropic", model: "m", cost_usd_micros: 80_000,
                                                      usage: Fleet::Contracts::Usage.new, created_at: "x"))
    run("raced")
    workflow("wf-child", "closed")
    workflow("wf-raced", "closed")
    allow(store).to receive(:close_orphaned_run).and_call_original
    allow(store).to receive(:close_orphaned_run).with(hash_including(run_id: "raced"))
                                                .and_return(Fleet::Registry::OrphanClose.new(closed: false))
    reconciler.sweep(tally)

    expect(tally.closed).to eq(["child"])
    expect(tally.spend_reconciled).to eq(["root"])
    expect(store.get_run("child").spend_usd_micros).to eq(80_000)
    expect(store.get_run("root").spend_usd_micros).to eq(80_000)
    expect(store.quota_usage(agent: agent, now: "2026-11-09T12:00:00Z").daily_usd_micros).to eq(80_000)
    expect(audit("raced", "reaper.closed_orphan")).to be_nil
    expect(teardown).not_to have_received(:call).with("raced")
  end

  it "records a per-run error when Temporal cannot be asked and leaves the run open" do
    run("down")
    down = Temporalio::Error::RPCError.new("unavailable", code: 14, raw_grpc_status: nil)
    allow(workflows).to receive(:state).and_raise(down)
    reconciler.sweep(tally)
    expect(tally.errors).to eq("down" => "Temporalio::Error::RPCError: unavailable")
    expect(store.get_run("down").status).to eq("running")
  end

  describe "paging" do
    let(:batch) { 2 }

    before do
      %w[a b c].each_with_index do |id, i|
        run(id, started_at: "2026-11-09T11:0#{i}:00Z")
        workflow("wf-#{id}", "running", id)
      end
    end

    define_method(:set_cursor) do |value|
      current = store.get_cursor("reaper:active_runs")
      store.put_cursor(Fleet::Registry::CursorRecord.new(key: "reaper:active_runs", value: value, updated_at: "x"),
                       expected_version: current&.version)
    end

    it "covers a batch per tick after a cursor and wraps around at the end" do
      reconciler.sweep(tally)
      expect(store.get_cursor("reaper:active_runs").value).to eq('["2026-11-09T11:01:00Z","b"]')
      reconciler.sweep(tally)
      expect(store.get_cursor("reaper:active_runs").value).to be_nil # c was the end
      reconciler.sweep(tally)
      expect(tally.checked).to eq(5)
      expect(workflows).to have_received(:state).with("wf-c", namespace: nil).once
      expect(workflows).to have_received(:state).with("wf-a", namespace: nil).twice
    end

    it "starts over when the cursor points past the last run or cannot be read" do
      set_cursor('["2027-01-01T00:00:00Z",""]')
      reconciler.sweep(tally)
      expect(tally.checked).to eq(2)
      set_cursor("not json")
      reconciler.sweep(tally)
      set_cursor("[1,2]")
      reconciler.sweep(tally)
      expect(tally.checked).to eq(6)
      expect(workflows).to have_received(:state).with("wf-a", namespace: nil).exactly(3).times
    end
  end
end

# typed: false
# frozen_string_literal: true

require "fleet/control/reaper"
require "support/factories"

RSpec.describe Fleet::Control::Reaper do
  subject(:reaper) do
    described_class.new(store: store, backends: backends, vault: vault, grace_seconds: 60, clock: clock)
  end

  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:backend) { typed_double(Fleet::Control::Sandbox::Backend, mode: "local", stop: nil) }
  let(:backends) { { "local" => backend } }
  let(:vault) { typed_double(Fleet::Control::Vault, revoke_run: nil) }
  let(:clock) { -> { Time.utc(2026, 10, 31, 2, 0, 0) } }
  let(:index) { Fleet::Control::SandboxIndex.new(store: store) }
  let(:plan) { Factories.run_plan(budget: Factories.budget(max_wallclock_seconds: 600)) }

  before do
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                   bundle_uri: "file:///b", plan: plan, created_at: "x"
                                 ))
  end

  define_method(:run) do |id, started_at:, status: "running", bundle_hash: "sha256:abc"|
    store.create_run(Factories.run_record(run_id: id, started_at: started_at, status: status, bundle_hash: bundle_hash))
  end

  define_method(:indexed) do |id, mode: "local", accessor: "acc-#{id}"|
    index.record(Fleet::Control::SandboxIndex::Entry.new(run_id: id, sandbox_id: "#{mode}:#{id}", mode: mode,
                                                         task_queue: "q", accessor: accessor, recorded_at: "x"))
  end

  it "leaves open runs alone without a Temporal client, however long past their wallclock" do
    run("old", started_at: "2026-10-30T00:00:00Z")
    indexed("old")
    result = reaper.sweep
    expect(result.to_h).to include("checked" => 0, "closed" => [], "swept" => [])
    expect(store.get_run("old").status).to eq("running")
    expect(backend).not_to have_received(:stop)
  end

  describe "open runs" do
    subject(:reaper) do
      described_class.new(store: store, backends: backends, vault: vault, workflows: workflows, clock: clock)
    end

    let(:workflows) { typed_double(Fleet::Control::WorkflowProbe) }

    define_method(:workflow) do |id, status, owner = nil|
      allow(workflows).to receive(:state).with(id, namespace: "default")
                                         .and_return(Fleet::Control::WorkflowProbe::State.new(status: status,
                                                                                              run_id: owner))
    end

    define_method(:open_run) do |id, status: "running", parent: nil|
      lineage = Fleet::Contracts::Lineage.new(root_run_id: parent || id, parent_run_id: parent, depth: parent ? 1 : 0)
      store.create_run(Factories.run_record(run_id: id, status: status, started_at: "2026-10-31T01:59:00Z",
                                            lineage: lineage, workflow_id: "wf-#{id}", workflow_namespace: "default"))
    end

    it "closes a terminated parent and its abandoned child, stops their sandboxes and revokes their tokens once" do
      open_run("parent")
      open_run("child", status: "waiting_approval", parent: "parent")
      open_run("busy")
      workflow("wf-parent", "closed", "parent")
      workflow("wf-child", "closed", "child")
      workflow("wf-busy", "running", "busy")
      %w[parent child busy].each { |id| indexed(id) }

      result = reaper.sweep
      expect(result.to_h).to include("checked" => 3, "closed" => %w[child parent], "swept" => %w[child parent],
                                     "errors" => {})
      expect(%w[parent child busy].map { |id| store.get_run(id).status }).to eq(%w[failed failed running])
      expect(vault).to have_received(:revoke_run).with(run_id: "child", accessor: "acc-child").once
      expect(vault).to have_received(:revoke_run).with(run_id: "parent", accessor: "acc-parent").once
      expect(backend).not_to have_received(:stop).with(run_id: "busy", sandbox_id: anything)
      expect(store.audit_for_run("child").map(&:kind)).to include("reaper.closed_orphan", "credential_revoked",
                                                                  "reaper.swept")

      second = reaper.sweep # a second pass (or another replica) finds nothing left
      expect(second.to_h).to include("closed" => [], "swept" => [])
      expect(vault).to have_received(:revoke_run).twice
      expect(store.audit_for_run("child").count { |e| e.kind == "reaper.closed_orphan" }).to eq(1)
    end

    it "records a per-run error when the sandbox backend is missing or fails, after closing the run" do
      open_run("k8s")
      open_run("broken")
      workflow("wf-k8s", "missing")
      workflow("wf-broken", "missing")
      indexed("k8s", mode: "kubernetes")
      indexed("broken")
      allow(backend).to receive(:stop).with(run_id: "broken", sandbox_id: "local:broken").and_raise("kaboom")
      result = reaper.sweep
      expect(result.swept).to eq([])
      expect(result.errors["k8s"]).to include('no backend for mode "kubernetes"')
      expect(result.errors["broken"]).to eq("RuntimeError: kaboom")
    end

    it "reconciles a finished run's spend with the ledger after the grace" do
      store.create_run(Factories.run_record(run_id: "done", status: "succeeded", started_at: "2026-10-31T00:00:00Z"))
      store.update_run("done", { finished_at: "2026-10-31T00:30:00Z", spend_usd_micros: 9 })
      expect(reaper.sweep.spend_reconciled).to eq(["done"])
      expect(store.get_run("done").spend_usd_micros).to eq(0)
    end
  end

  describe "kubernetes sandboxes" do
    let(:kubernetes) { typed_double(Fleet::Control::Sandbox::KubernetesBackend, mode: "kubernetes", delete: nil) }
    let(:with_k8s) { described_class.new(store: store, backends: { "kubernetes" => kubernetes }, clock: clock) }

    it "deletes the objects of closed runs" do
      run("done", started_at: "2026-10-31T01:00:00Z", status: "canceled")
      object = Fleet::Control::Sandbox::KubernetesBackend::Recorded.new(run_id: "done", kind: "Pod",
                                                                        name: "fleet-run-done")
      allow(kubernetes).to receive(:recorded).and_return([object])
      expect(with_k8s.sweep.kubernetes).to eq(["done"])
      expect(kubernetes).to have_received(:delete).with(object)
    end

    it "reports a namespace it cannot list and carries on" do
      allow(kubernetes).to receive(:recorded).and_raise(Fleet::Control::Sandbox::Error, "kubectl get failed: denied")
      result = with_k8s.sweep
      expect(result.errors).to eq("kubernetes" => "Fleet::Control::Sandbox::Error: kubectl get failed: denied")
      expect(result.kubernetes).to eq([])
    end
  end

  describe "pending runs" do
    subject(:reaper) do
      described_class.new(store: store, backends: backends, vault: vault, workflows: workflows, grace_seconds: 60,
                          pending_grace_ms: 600_000, clock: clock)
    end

    let(:workflows) { typed_double(Fleet::Control::WorkflowProbe) }
    let(:agent) { Factories.agent_ref }
    let(:next_run) { Factories.run_record(run_id: "next", status: "pending", started_at: "2026-10-31T01:59:00Z") }

    define_method(:admit) do |record, max_parallel: 100|
      store.admit_run(record, max_parallel: max_parallel, now_ms: Time.utc(2026, 10, 31, 1).to_i * 1000,
                              window_ms: 3_600_000).status
    end

    # A pending run admitted at `started_at` (with its trigger-event receipt) with a 5 USD
    # reservation. `workflow_id` and `namespace` are what the run row records; `audited` is
    # a workflow id named only by the gateway's trigger_accepted audit, as rows written
    # before the row recorded it have.
    define_method(:pending_run) do |id, started_at: "2026-10-31T01:00:00Z", workflow_id: nil, namespace: nil,
                                    audited: nil|
      admit(Factories.run_record(run_id: id, trigger_id: "evt_#{id}", started_at: started_at, status: "pending",
                                 workflow_id: workflow_id, workflow_namespace: namespace))
      store.reserve_quota(agent: agent, run_id: id, amount_usd_micros: 5_000_000, daily_cap_micros: nil,
                          monthly_cap_micros: nil, now: "2026-10-31T01:00:00Z")
      store.record_audit(Fleet::Registry::AuditEvent.new(run_id: id, kind: "sandbox_started", created_at: "x"))
      return if audited.nil?

      store.record_audit(Fleet::Registry::AuditEvent.new(run_id: id, kind: "trigger_accepted", created_at: "x",
                                                         detail: { "workflow_id" => audited }))
    end

    define_method(:workflow) do |id, status, run_id = nil, namespace: nil|
      allow(workflows).to receive(:state).with(id, namespace: namespace)
                                         .and_return(Fleet::Control::WorkflowProbe::State.new(status: status,
                                                                                              run_id: run_id))
    end

    define_method(:reaped_audit) do |id|
      store.audit_for_run(id).find { |e| e.kind == "reaper.closed_pending" }
    end

    it "closes a pending run past the grace period that never launched, settles it, and frees its slot" do
      pending_run("lost", workflow_id: "wf-lost", namespace: "default")
      pending_run("fresh", started_at: "2026-10-31T01:55:00Z", workflow_id: "wf-fresh") # inside the 10 minute grace
      workflow("wf-lost", "missing", namespace: "default")
      expect(admit(next_run, max_parallel: 2)).to eq("full")

      result = reaper.sweep
      expect(result.closed).to eq(["lost"])
      expect(result.settled).to eq(["lost"])
      expect(result.released).to eq(["lost"])
      expect(result.errors).to eq({})
      lost = store.get_run("lost")
      expect([lost.status, lost.finished_at, lost.spend_usd_micros]).to eq(["failed", "2026-10-31T02:00:00Z", 0])
      expect(lost.outcome.summary).to eq("orphaned: workflow wf-lost does not exist")
      expect(reaped_audit("lost").to_h).to include(
        "actor" => "reaper",
        "detail" => { "status" => "failed", "reason" => "orphaned: workflow wf-lost does not exist",
                      "from_status" => "pending", "workflow_id" => "wf-lost", "workflow_status" => "missing",
                      "spend_usd_micros" => 0, "quota_settled" => true, "receipt_released" => true }
      )
      expect(store.get_run("fresh").status).to eq("pending")
      expect(store.quota_usage(agent: agent, now: "2026-10-31T02:00:00Z").reserved_usd_micros)
        .to eq(5_000_000) # fresh only
      expect(admit(next_run, max_parallel: 2)).to eq("admitted")
      retried = Factories.run_record(run_id: "retry", trigger_id: "evt_lost", started_at: "2026-10-31T01:59:00Z")
      expect(admit(retried)).to eq("admitted") # its receipt was released with it: not a duplicate

      expect(reaper.sweep.closed).to eq([]) # a second tick finds nothing left to close
      expect(store.audit_for_run("lost").count { |e| e.kind == "reaper.closed_pending" }).to eq(1)
    end

    it "closes runs whose audited workflow is missing, closed, or another run's, and leaves running ones alone" do
      pending_run("missing", audited: "wf-missing")
      pending_run("closed", audited: "wf-closed")
      pending_run("loser", audited: "wf-shared")
      pending_run("running", audited: "wf-running")
      pending_run("unowned", audited: "wf-unowned")
      workflow("wf-missing", "missing")
      workflow("wf-closed", "closed", "closed")
      workflow("wf-shared", "running", "winner")
      workflow("wf-running", "running", "running")
      workflow("wf-unowned", "running")
      store.record_cost(Fleet::Registry::CostRecord.new(run_id: "closed", turn: 1, agent: agent, root_run_id: "closed",
                                                        provider: "anthropic", model: "m", cost_usd_micros: 1_500_000,
                                                        usage: Fleet::Contracts::Usage.new, created_at: "x"))
      indexed("closed")

      result = reaper.sweep
      expect(result.closed).to contain_exactly("missing", "closed", "loser")
      expect(result.swept).to eq(["closed"])
      expect(backend).to have_received(:stop).with(run_id: "closed", sandbox_id: "local:closed")
      expect(%w[missing closed loser running unowned].map { |id| store.get_run(id).status })
        .to eq(%w[failed failed canceled pending pending])
      expect(store.get_run("missing").outcome.summary).to eq("orphaned: workflow wf-missing does not exist")
      expect(store.get_run("closed").outcome.summary)
        .to eq("orphaned: workflow wf-closed closed without finishing the run")
      expect(store.get_run("closed").spend_usd_micros).to eq(1_500_000)
      expect(store.get_run("loser").outcome.summary).to eq("orphaned: duplicate of winner (workflow wf-shared)")
      expect(reaped_audit("closed").detail).to include("spend_usd_micros" => 1_500_000, "quota_settled" => true)
      expect(reaped_audit("running")).to be_nil
      expect(store.quota_usage(agent: agent, now: "2026-10-31T02:00:00Z").to_h)
        .to include("reserved_usd_micros" => 10_000_000, "daily_usd_micros" => 11_500_000) # running + unowned reserved
    end

    it "probes the workflow and namespace the run row records, ahead of any audit" do
      pending_run("live", workflow_id: "wf-live", namespace: "fleet-test", audited: "wf-stale")
      pending_run("gone", workflow_id: "wf-gone", namespace: "fleet-test")
      workflow("wf-live", "running", "live", namespace: "fleet-test")
      workflow("wf-gone", "closed", namespace: "fleet-test")

      result = reaper.sweep
      expect(result.closed).to eq(["gone"])
      expect(store.get_run("live").status).to eq("pending")
      expect(store.get_run("gone").outcome.summary).to eq("orphaned: workflow wf-gone closed without finishing the run")
      expect(workflows).not_to have_received(:state).with("wf-stale", namespace: anything)
    end

    it "leaves alone a run whose namespace the probe cannot see, or that names no workflow at all" do
      pending_run("elsewhere", workflow_id: "wf-ephemeral", namespace: "fleet-test-ephemeral-1")
      workflow("wf-ephemeral", "unknown", namespace: "fleet-test-ephemeral-1")
      pending_run("unnamed") # started without the gateway before runs recorded their workflow
      run("odd", started_at: "2026-10-31T01:00:00Z", status: "pending")
      store.record_audit(Fleet::Registry::AuditEvent.new(run_id: "odd", kind: "trigger_accepted", created_at: "x",
                                                         detail: { "workflow_id" => 7 }))

      expect(reaper.sweep.to_h).to include("closed" => [], "settled" => [], "errors" => {})
      expect(%w[elsewhere unnamed odd].map { |id| store.get_run(id).status }).to all(eq("pending"))
      expect(workflows).to have_received(:state).once
      expect(store.quota_usage(agent: agent, now: "2026-10-31T02:00:00Z").reserved_usd_micros).to eq(10_000_000)
    end

    it "closes a lost run that holds no reservation or receipt without reporting either" do
      store.create_run(Factories.run_record(run_id: "bare", status: "pending", started_at: "2026-10-31T01:00:00Z",
                                            workflow_id: "wf-bare"))
      workflow("wf-bare", "missing")
      expect(reaper.sweep.to_h).to include("closed" => ["bare"], "settled" => [], "released" => [])
    end

    it "does not audit or count a run another reaper closed first" do
      pending_run("raced", workflow_id: "wf-raced")
      workflow("wf-raced", "missing")
      allow(store).to receive(:close_orphaned_run).and_return(Fleet::Registry::OrphanClose.new(closed: false))
      expect(reaper.sweep.to_h).to include("closed" => [], "settled" => [], "errors" => {})
      expect(reaped_audit("raced")).to be_nil
    end

    it "records a per-run error and leaves the run pending when Temporal cannot be asked" do
      pending_run("unknown", workflow_id: "wf-down")
      down = Temporalio::Error::RPCError.new("unavailable", code: 14, raw_grpc_status: nil)
      allow(workflows).to receive(:state).with("wf-down", namespace: nil).and_raise(down)
      result = reaper.sweep
      expect(result.errors).to eq("unknown" => "Temporalio::Error::RPCError: unavailable")
      expect(store.get_run("unknown").status).to eq("pending")
    end
  end

  it "stops local sandboxes whose run is closed through the local backend" do
    run("done", started_at: "2026-10-31T01:59:00Z", status: "succeeded")
    local = typed_double(Fleet::Control::Sandbox::LocalBackend, mode: "local", stop: nil, recorded: [
                           Fleet::Control::Sandbox::LocalBackend::Recorded.new(run_id: "done", pid: 77, orphaned: false)
                         ])
    with_local = described_class.new(store: store, backends: { "local" => local }, clock: clock)
    expect(with_local.sweep.local).to eq(["done"])
    expect(local).to have_received(:stop).with(run_id: "done", sandbox_id: "local:77")
  end

  describe "trigger receipts" do
    let(:now_ms) { Time.utc(2026, 10, 31, 2).to_i * 1000 }

    it "prunes receipts older than the dedupe window in batches until one comes back short" do
      allow(store).to receive(:prune_receipts).and_return(1_000, 1_000, 7)
      windowed = described_class.new(store: store, backends: {}, clock: clock, receipt_window_ms: 3_600_000)
      expect(windowed.sweep.receipts_pruned).to eq(2_007)
      expect(store).to have_received(:prune_receipts).with(expired_at_ms: now_ms - 3_600_000, limit: 1_000).thrice
    end

    it "stops after a bounded number of batches and leaves the rest for the next tick" do
      allow(store).to receive(:prune_receipts).and_return(1_000)
      expect(reaper.sweep.receipts_pruned).to eq(10_000)
      expect(store).to have_received(:prune_receipts)
        .with(expired_at_ms: now_ms - (168 * 3_600_000), limit: 1_000).exactly(10).times
    end
  end

  describe "live stream rows" do
    it "prunes the stream rows of runs finished before the retention window, in bounded batches" do
      run("old", started_at: "2026-10-30T00:00:00Z", status: "succeeded")
      store.update_run("old", { finished_at: "2026-10-30T01:00:00Z" })
      run("recent", started_at: "2026-10-31T01:00:00Z", status: "succeeded")
      store.update_run("recent", { finished_at: "2026-10-31T01:30:00Z" })
      event = Fleet::Registry::NewStreamEvent.new(kind: "text_delta", payload: { "text" => "x" })
      store.streams.append("old", [event, event], now_ms: 1)
      store.streams.append("recent", [event], now_ms: 1)
      kept = described_class.new(store: store, backends: {}, clock: clock, stream_retention_ms: 3_600_000)
      expect(kept.sweep.stream_events_pruned).to eq(2)
      expect(store.streams.after("old", after_seq: 0, limit: 10)).to be_empty
      expect(store.streams.after("recent", after_seq: 0, limit: 10).size).to eq(1)
    end

    it "stops after a bounded number of batches" do
      allow(store.streams).to receive(:prune).and_return(1_000)
      expect(reaper.sweep.stream_events_pruned).to eq(10_000)
      expect(store.streams).to have_received(:prune).with(finished_before: "2026-10-28T02:00:00Z", limit: 1_000)
                                                    .exactly(10).times
    end
  end

  it "stops sandboxes without Vault" do
    run("old", started_at: "2026-10-31T00:00:00Z", status: "pending")
    indexed("old")
    probe = typed_double(Fleet::Control::WorkflowProbe,
                         state: Fleet::Control::WorkflowProbe::State.new(status: "missing"))
    store.update_run("old", { workflow_id: "wf-old" })
    no_vault = described_class.new(store: store, backends: backends, workflows: probe, clock: clock)
    expect(no_vault.sweep.swept).to eq(["old"])
  end
end

RSpec.describe Fleet::Control::ReaperSweepActivity do
  it "is registered as reaper.sweep and returns the sweep result" do
    reaper = typed_double(Fleet::Control::Reaper,
                          sweep: Fleet::Control::Reaper::Result.new(checked: 1, swept: ["r"]))
    activity = described_class.new(reaper: reaper)
    expect(Temporalio::Activity::Definition::Info.from_activity(activity).name).to eq("reaper.sweep")
    expect(activity.execute).to eq("checked" => 1, "swept" => ["r"], "settled" => [], "closed" => [], "local" => [],
                                   "kubernetes" => [], "released" => [], "spend_reconciled" => [],
                                   "receipts_pruned" => 0, "stream_events_pruned" => 0, "errors" => {})
  end
end

RSpec.describe Fleet::Control::ReaperWorkflow do
  it "runs the sweep activity on the control queue" do
    allow(Temporalio::Workflow).to receive(:execute_activity).and_return({ "swept" => [] })
    expect(described_class.new.execute).to eq("swept" => [])
    expect(Temporalio::Workflow).to have_received(:execute_activity)
      .with("reaper.sweep", {}, hash_including(task_queue: "control", start_to_close_timeout: 240))
  end
end

# typed: false
# frozen_string_literal: true

require "support/ui_requests"

# The UI on the in-memory registry (local runs): listings fall back to the Store interface.
RSpec.describe "the web UI on the in-memory registry", type: :request do
  include_context "with the ui runtime"

  before { Fleet::Gateway::Runtime.store = Fleet::Registry::MemoryStore.new }

  it "renders every page empty" do
    %w[/ui /ui/runs /ui/approvals /ui/agents /ui/spend /ui/teams/payments].each do |path|
      get path, headers: as_alice
      expect(response).to have_http_status(:ok), path
    end
    expect(response.body).to include("No cost records this month.")
  end

  it "lists runs of active agents newest first with the filters applied" do
    register_agent
    register_agent(team: "infra", name: "reaper")
    seed_run(run_id: "run_old", started_at: "2026-10-30T00:00:00Z", status: "succeeded")
    seed_run(run_id: "run_new", started_at: "2026-10-31T00:00:00Z", status: "running")
    seed_run(run_id: "run_infra", agent: Factories.agent_ref(team: "infra", name: "reaper"), status: "running")
    seed_run(run_id: "run_orphan", agent: Factories.agent_ref(team: "infra", name: "retired"), status: "running")

    get "/ui/runs", headers: as_alice
    body = response.body
    expect(body.index("run_new")).to be < body.index("run_old")
    expect(body).to include("run_infra")
    expect(body).not_to include("run_orphan")
    get "/ui/runs", params: { team: "payments", status: "running" }, headers: as_alice
    expect(response.body).to include("run_new")
    expect(response.body).not_to include("run_old")
    expect(response.body).not_to include("run_infra")
    get "/ui/runs", params: { agent: "reaper" }, headers: as_alice
    expect(response.body).to include("run_infra")
    expect(response.body).not_to include("run_new")

    get "/ui", headers: as_alice
    expect(response.body).to include('<div class="value">2</div>')
  end

  it "finds pending approvals through the audit trail and shows the run without a ledger" do
    register_agent
    seed_run(run_id: "run_1", status: "waiting_approval")
    record_approval(approval_request("run_1"))
    decided = Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:2:call_2", approved: true, approver: "bob")
    record_approval(approval_request("run_1", id: "run_1:2:call_2"), decision: decided)
    audit("run_1", "approval.requested", { "request_id" => "run_1:9:gone" })
    cost("run_1", 1, cost_usd_micros: 500_000)

    get "/ui/approvals", headers: as_alice
    expect(response.body).to include("run_1:1:call_1")
    expect(response.body).not_to include("run_1:2:call_2")

    get "/ui/runs/run_1", headers: as_alice
    expect(response.body).to include("No ledger rows for this run.").and include("$0.5000 in the ledger")

    get "/ui/agents/payments/k8s-alert-triage", headers: as_alice
    expect(response.body).to include("$0.5000")
    get "/ui/spend", headers: as_alice
    expect(response.body).to include("payments/k8s-alert-triage").and include("$0.5000")
  end

  it "builds the catalog from the Store interface: newest run per agent, spend, and the active version" do
    register_agent
    register_agent(team: "infra", name: "reaper")
    seed_run(run_id: "run_old", started_at: "2026-10-30T00:00:00Z", status: "failed")
    seed_run(run_id: "run_new", started_at: "2026-10-31T00:00:00Z", status: "succeeded")
    cost("run_new", 1, cost_usd_micros: 500_000)

    get "/ui/agents", headers: as_alice
    body = response.body
    expect(body).to include(%(href="/ui/runs/run_new")).and include("$0.5000").and include("never")
    expect(body).not_to include("run_old")

    get "/ui/agents/payments/k8s-alert-triage", headers: as_alice
    expect(response.body).to include("<td>active</td>").and include("No canary rollouts.")
  end
end

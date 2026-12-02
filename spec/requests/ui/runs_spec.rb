# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "GET /ui/runs", type: :request do
  include_context "with the ui runtime"

  it "requires authentication and shows the empty state" do
    get "/ui/runs"
    expect(response).to have_http_status(:unauthorized)
    get "/ui/runs", headers: as_alice
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("No runs.")
  end

  it "lists runs newest first with filters for team, agent, and status" do
    register_agent
    seed_run(run_id: "run_old", started_at: "2026-10-30T00:00:00Z", status: "succeeded",
             finished_at: "2026-10-30T00:05:00Z", turns: 3, tool_calls: 2, spend_usd_micros: 500_000)
    seed_run(run_id: "run_new", started_at: "2026-10-31T00:00:00Z", status: "running")
    seed_run(run_id: "run_other", agent: Factories.agent_ref(team: "infra", name: "reaper"), status: "failed")

    get "/ui/runs", headers: as_alice
    body = response.body
    expect(body.index("run_new")).to be < body.index("run_old")
    expect(body).to include("run_other").and include('badge badge-succeeded">succeeded<')
    expect(body).to include('<option value="infra"').and include('<option value="reaper"')

    get "/ui/runs", params: { team: "payments" }, headers: as_alice
    expect(response.body).to include("run_new").and include("run_old")
    expect(response.body).not_to include("run_other")
    expect(response.body).to include('<option value="payments" selected>')

    get "/ui/runs", params: { agent: "reaper", status: "failed" }, headers: as_alice
    expect(response.body).to include("run_other")
    expect(response.body).not_to include("run_new")
    expect(response.body).to include('<option value="reaper" selected>').and include('<option value="failed" selected>')

    get "/ui/runs", params: { status: "canceled", team: "" }, headers: as_alice
    expect(response.body).to include("No runs.")
  end
end

RSpec.describe "GET /ui/runs/:run_id", type: :request do
  include_context "with the ui runtime"

  let(:blob_ref) { store.put_blob("full tool output " * 10, content_type: "text/plain") }

  it "renders 404 for an unknown run" do
    get "/ui/runs/run_missing", headers: as_alice
    expect(response).to have_http_status(:not_found)
    expect(response.body).to include("unknown run run_missing")
  end

  it "renders a minimal run without transcript, ledger, or workflow" do
    seed_run(run_id: "run_bare", workflow: false, status: "succeeded", finished_at: "2026-10-31T00:01:30Z")
    get "/ui/runs/run_bare", headers: as_alice
    body = response.body
    expect(response).to have_http_status(:ok)
    expect(body).to include("unknown source").and include("1m 30s")
    expect(body).to include("No messages recorded yet.").and include("No ledger rows for this run.")
    expect(body).to include("No tool call records.").and include("No audit events.")
    expect(body).to include("No approval requests.")
    expect(body).not_to include("signals/cancel")
  end

  it "renders the transcript by epoch, tool calls, costs, audit, lineage, and actions" do
    lineage = Factories.lineage(root_run_id: "run_root", parent_run_id: "run_root", depth: 1, spawn_binding: "triage")
    outcome = Fleet::Contracts::RunOutcome.new(status: "waiting_approval", summary: "paused", actions_taken: ["x"])
    seed_run(run_id: "run_full", status: "waiting_approval", lineage: lineage, outcome: outcome)
    message("run_full", 0, "system", content: "You are a triage assistant.")
    message("run_full", 1, "user", content: "hello")
    call = Fleet::Contracts::ToolCall.new(id: "call_1", name: "loki__query", arguments: { "query" => "{app=\"api\"}" })
    message("run_full", 2, "assistant", content: "Looking.", tool_calls: [call])
    message("run_full", 3, "tool", content: "logs [output truncated]", tool_call_id: "call_1", content_ref: blob_ref)
    message("run_full", 4, "tool", content: "", tool_call_id: "call_2", content_ref: "sandbox-output:call_2")
    message("run_full", 0, "assistant", epoch: 1, content: "Summary after compaction")
    cost("run_full", 1, cost_usd_micros: 12_300)
    cost("run_full", 2, cost_usd_micros: 20_000)
    tool_call("run_full", 1, result_status: "ok", credentials_used: ["k8s-admin"])
    decision = Fleet::Contracts::PolicyDecision.new(action: "deny", source: "yaml", reason: "not allowlisted")
    tool_call("run_full", 2, status: "denied", decision: decision)
    audit("run_full", "credential_issued", { "kind" => "vault_run_token", "accessor" => "a" * 300 })

    get "/ui/runs/run_full", headers: as_alice
    body = response.body
    expect(response).to have_http_status(:ok)
    expect(body).to include("Epoch 0").and include("Epoch 1").and include("Summary after compaction")
    expect(body).to include("loki__query").and include("&quot;query&quot;: &quot;{app=").and include("call_1")
    expect(body).to include("/ui/runs/run_full/blobs/#{blob_ref}").and include("kept in the sandbox as")
    expect(body).to include("$0.0123").and include("$0.0323").and include("anthropic/claude-sonnet-5-5")
    expect(body).to include("· turn 1 · finished (ok)").and include('href="/ui/teams/payments"')
    expect(body).to include("finished (ok)").and include("deny by yaml: not allowlisted").and include("k8s-admin")
    expect(body).to include("credential_issued").and include("…")
    expect(body).to include("/ui/runs/run_root").and include("(binding triage)")
    expect(body).to include("waiting_approval: paused").and include("<li>x</li>")
    expect(body).to include("api <span").and include("signals/cancel").and include("signals/pause")
  end

  it "lists the run's subagents with their subtree spend, and links a child back to its parent" do
    seed_run(run_id: "run_top", spend_usd_micros: 61_000)
    child = Factories.lineage(root_run_id: "run_top", parent_run_id: "run_top", depth: 1, spawn_binding: "run_top:1:c")
    seed_run(run_id: "run_top_s1", status: "succeeded", lineage: child, started_at: "2026-10-31T00:01:00Z",
             agent: Factories.agent_ref(name: "log-digger"))
    grandchild = Factories.lineage(root_run_id: "run_top", parent_run_id: "run_top_s1", depth: 2)
    seed_run(run_id: "run_top_s1_s1", status: "canceled", lineage: grandchild)
    cost("run_top", 1, cost_usd_micros: 1_000)
    cost("run_top_s1", 1, cost_usd_micros: 20_000, root_run_id: "run_top")
    cost("run_top_s1_s1", 1, cost_usd_micros: 40_000, root_run_id: "run_top")

    get "/ui/runs/run_top", headers: as_alice
    body = response.body
    expect(body).to include("<h2>Subagents</h2>").and include('href="/ui/runs/run_top_s1"')
    expect(body).to include("payments/log-digger").and include("$0.06") # child subtree: 20_000 + 40_000
    expect(body).not_to include('href="/ui/runs/run_top_s1_s1"') # grandchildren are listed on their parent

    get "/ui/runs/run_top_s1", headers: as_alice
    body = response.body
    expect(body).to include("parent <a class=\"mono\" href=\"/ui/runs/run_top\"").and include("depth 1")
    expect(body).to include('href="/ui/runs/run_top_s1_s1"').and include("canceled")

    get "/ui/runs/run_top_s1_s1", headers: as_alice
    expect(response.body).not_to include("<h2>Subagents</h2>")
  end

  it "shows cache reads, cache writes and the cache hit share per turn" do
    seed_run(run_id: "run_cache")
    cost("run_cache", 1, usage: Fleet::Contracts::Usage.new(input_tokens: 400, output_tokens: 20,
                                                            cache_creation_tokens: 4_600))
    cost("run_cache", 2, usage: Fleet::Contracts::Usage.new(input_tokens: 150, output_tokens: 20, cached_tokens: 4_250,
                                                            cache_creation_tokens: 600))
    get "/ui/runs/run_cache", headers: as_alice
    body = response.body
    expect(body).to include("Cache read").and include("Cache write").and include("Cache hit")
    expect(body).to include(">4600<").and include(">0%<")
    expect(body).to include(">4250<").and include(">600<").and include(">85%<")
  end
end

RSpec.describe "GET /ui/runs/:run_id transcript details", type: :request do
  include_context "with the ui runtime"

  it "shows a policy decision inline with the call and a call without a record" do
    seed_run(run_id: "run_1")
    denied = Fleet::Contracts::ToolCall.new(id: "call_1", name: "loki__query", arguments: {})
    unrecorded = Fleet::Contracts::ToolCall.new(id: "call_x", name: "shell", arguments: {})
    message("run_1", 0, "assistant", content: "", tool_calls: [denied, unrecorded])
    decision = Fleet::Contracts::PolicyDecision.new(action: "deny", source: "appa", reason: "untrusted input")
    tool_call("run_1", 1, status: "denied", decision: decision)

    get "/ui/runs/run_1", headers: as_alice
    body = response.body
    expect(body).to include("· turn 1 · denied").and include("Policy: deny by appa: untrusted input")
    expect(body).to include("<strong class=\"mono\">shell</strong>")
  end

  it "shows each recorded call's source and server, with a dash for records that have none" do
    seed_run(run_id: "run_1")
    tool_call("run_1", 1, source: "mcp", server: "loki")
    tool_call("run_1", 2)

    get "/ui/runs/run_1", headers: as_alice
    row = %r{<td class="mono">loki__query\(.*?\)</td>\s*<td>(.*?)</td>\s*<td class="mono">(.*?)</td>}
    expect(response.body).to include("<th>Source</th><th>Server</th>")
    expect(response.body.scan(row)).to eq([%w[mcp loki], %w[— —]])
  end

  it "shows the run's approvals inline with their calls and in the approvals table" do
    seed_run(run_id: "run_1")
    message("run_1", 0, "assistant", tool_calls: [Fleet::Contracts::ToolCall.new(id: "call_1", name: "loki__query")])
    approved = Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:1:call_1", approved: true, approver: "bob")
    record_approval(approval_request("run_1"), decision: approved)
    record_approval(approval_request("run_1", id: "run_1:2:call_9",
                                              call: Fleet::Contracts::ToolCall.new(id: "call_9", name: "shell")))

    get "/ui/runs/run_1", headers: as_alice
    body = response.body
    expect(body).to include('Approval <a class="mono" href="/ui/approvals/run_1:1:call_1">')
    expect(body).to include("approved by bob").and include("run_1:2:call_9").and include("<td>pending</td>")
  end
end

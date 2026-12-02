# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "GET /ui/approvals", type: :request do
  include_context "with the ui runtime"

  it "requires authentication and shows the empty inbox" do
    get "/ui/approvals"
    expect(response).to have_http_status(:unauthorized)
    get "/ui/approvals", headers: as_alice
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Nothing is waiting for approval.")
  end

  it "lists only undecided requests with the exact call, reason, credential, run, and time left" do
    seed_run(run_id: "run_1", status: "waiting_approval")
    record_approval(approval_request("run_1"))
    record_approval(approval_request("run_1", id: "run_1:2:call_2", credential: nil,
                                              expires_at: "2020-01-01T00:00:00Z"))
    decided = Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:3:call_3", approved: true, approver: "bob")
    record_approval(approval_request("run_1", id: "run_1:3:call_3"), decision: decided)

    get "/ui/approvals", headers: as_alice
    body = response.body
    expect(body).to include("run_1:1:call_1").and include("run_1:2:call_2")
    expect(body).not_to include("run_1:3:call_3")
    expect(body).to include("k8s__delete_pod({&quot;pod&quot;:&quot;api-1&quot;})").and include("destructive tool")
    expect(body).to include("k8s-admin").and include("expired").and match(/\d+m \d+s left/)
    expect(body).to include('/ui/runs/run_1"').and include("turn 1")
    expect(body).to include('action="/ui/approvals/run_1:1:call_1/decision"')
  end
end

RSpec.describe "GET /ui/approvals/:id", type: :request do
  include_context "with the ui runtime"

  it "renders 404 for an unknown request" do
    get "/ui/approvals/nope", headers: as_alice
    expect(response).to have_http_status(:not_found)
    expect(response.body).to include("unknown approval request nope")
  end

  it "shows a pending request with the decision forms" do
    seed_run(run_id: "run_1")
    record_approval(approval_request("run_1", approvers: ["alice"], channel: "#ops"))
    get "/ui/approvals/run_1:1:call_1", headers: as_alice
    body = response.body
    expect(response).to have_http_status(:ok)
    expect(body).to include("<dd>pending</dd>").and include("&quot;pod&quot;: &quot;api-1&quot;")
    expect(body).to include("<dd>alice</dd>").and include("<dd>#ops</dd>").and include('name="note"')
    expect(body).not_to include("Untrusted inputs")
  end

  # ADR-0012: an escalated request lists the untrusted inputs, the trigger first.
  it "lists the untrusted inputs a request was escalated for" do
    seed_run(run_id: "run_1")
    record_approval(approval_request("run_1", tainted_by: ["trigger: alertmanager event evt_7", "turn 1: loki"]))
    get "/ui/approvals/run_1:1:call_1", headers: as_alice
    expect(response.body).to include("<dt>Untrusted inputs</dt>")
      .and include("<li>trigger: alertmanager event evt_7</li><li>turn 1: loki</li>")
  end

  it "shows a recorded decision instead of the forms" do
    seed_run(run_id: "run_1")
    decided = Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:1:call_1", approved: false, approver: "bob",
                                                     note: "wrong pod")
    record_approval(approval_request("run_1", credential: nil, approvers: []), decision: decided)
    get "/ui/approvals/run_1:1:call_1", headers: as_alice
    body = response.body
    expect(body).to include("denied by bob — wrong pod").and include("<dd>none</dd>").and include("<dd>anyone</dd>")
    expect(body).not_to include('name="note"')
  end
end

RSpec.describe "POST /ui/approvals/:id/decision", type: :request do
  include_context "with the ui runtime"

  before do
    seed_run(run_id: "run_1", status: "waiting_approval")
    record_approval(approval_request("run_1"))
  end

  it "requires authentication" do
    post "/ui/approvals/run_1:1:call_1/decision", params: { decision: "approve" }
    expect(response).to have_http_status(:unauthorized)
  end

  it "signals an approval with the UI user as approver and shows the outcome" do
    stub_signal
    post "/ui/approvals/run_1:1:call_1/decision", params: { decision: "approve", note: " looks fine " },
                                                  headers: as_alice
    expect(response).to redirect_to("/ui/approvals/run_1:1:call_1")
    expect(handle).to have_received(:signal).with("approval", { "request_id" => "run_1:1:call_1", "approved" => true,
                                                                "approver" => "alice", "note" => "looks fine" })
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Approved run_1:1:call_1 as alice; the decision was signaled to the run.")
  end

  it "signals a denial without a note" do
    stub_signal
    post "/ui/approvals/run_1:1:call_1/decision", params: { decision: "deny", note: "" }, headers: bearer("ui-secret")
    expect(handle).to have_received(:signal).with("approval", { "request_id" => "run_1:1:call_1", "approved" => false,
                                                                "approver" => "operator", "note" => nil })
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Denied run_1:1:call_1 as operator")
  end

  it "rejects unknown decisions and unknown requests" do
    post "/ui/approvals/run_1:1:call_1/decision", params: { decision: "maybe" }, headers: as_alice
    expect(response).to have_http_status(:not_found)
    expect(response.body).to include("unknown decision maybe")
    post "/ui/approvals/nope/decision", params: { decision: "approve" }, headers: as_alice
    expect(response).to have_http_status(:not_found)
  end

  it "records a decision on an OpenAPPA authority request in the registry, then signals the run" do
    appa = approval_request("run_1").to_h.merge("id" => "run_1:appa:appa_1")
    record_approval(Fleet::Contracts::ApprovalRequest.from_hash(appa))
    stub_signal
    post "/ui/approvals/run_1:appa:appa_1/decision", params: { decision: "approve", note: "ok" }, headers: as_alice
    decision = store.find_approval("run_1:appa:appa_1").decision.to_h
    expect(decision).to include("approved" => true, "approver" => "alice", "note" => "ok")
    expect(handle).to have_received(:signal).with("approval", decision).once
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Approved run_1:appa:appa_1 as alice; the decision was recorded for OpenAPPA.")

    post "/ui/approvals/run_1:appa:appa_1/decision", params: { decision: "deny" }, headers: as_alice
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Decision not delivered: approval run_1:appa:appa_1 already decided by alice.")
  end

  it "reports a decision that could not be delivered" do
    stub_signal(delivered: false)
    post "/ui/approvals/run_1:1:call_1/decision", params: { decision: "approve" }, headers: as_alice
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Decision not delivered: the workflow for run run_1 is not running.")
  end
end

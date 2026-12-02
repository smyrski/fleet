# typed: false
# frozen_string_literal: true

require "support/gateway_requests"

RSpec.describe "POST /appa/authority", type: :request do
  include_context "with the gateway runtime"

  let(:secrets) { { "api" => "api-secret", "appa" => "appa-secret" } }
  let(:token) { Fleet::AppaIdentity.run_token("appa-secret", "run_1") }
  let(:body) do
    { "version" => 1, "kind" => "authority", "name" => "fleet-approval",
      "declaration" => { "permits" => { "effects_containing" => [], "attention" => ["*"] } },
      "artifact" => { "tool" => "host/kagent/post_message", "arguments" => { "text" => "hi" },
                      "requirements" => [{ "kind" => "trust", "required" => "trusted" }] } }.to_json
  end
  let(:request_id) { "run_1:appa:#{Fleet::Gateway::Authority.call_id('post_message', { 'text' => 'hi' })}" }

  before { store.create_run(Factories.run_record(run_id: "run_1", workflow_id: "wf-1")) }

  it "requires a run token signed with the appa secret" do
    post_json "/appa/authority", body, bearer("appa-secret")
    expect(response).to have_http_status(:unauthorized)
    post_json "/appa/authority", body, bearer(Fleet::AppaIdentity.run_token("api-secret", "run_1"))
    expect(response).to have_http_status(:unauthorized)
    post_json "/appa/authority", body, {}
    expect(response).to have_http_status(:unauthorized)
  end

  it "answers pending at once, then approves once the signal records a decision and tells the workflow" do
    stub_signal
    post_json "/appa/authority", body, bearer(token)
    expect(response).to have_http_status(:conflict)
    expect(json).to eq("error" => "approval #{request_id} awaits a decision", "request_id" => request_id)
    expect(response.headers["X-Fleet-Approval-Request"]).to eq(request_id)

    decision = { "request_id" => request_id, "approved" => true, "approver" => "u1" }
    post_json "/runs/run_1/signals/approval", decision.to_json, bearer("api-secret")
    expect(response).to have_http_status(:accepted)
    expect(json).to eq("run_id" => "run_1", "request_id" => request_id, "approved" => true, "recorded" => true)
    expect(client).to have_received(:workflow_handle).with("wf-1")
    expect(handle).to have_received(:signal).with("approval", decision)

    post_json "/appa/authority", body, bearer(token)
    expect(response).to have_http_status(:ok)
    expect(json["answer"]).to eq("ruling" => "approve", "reason" => "approved by u1")
  end

  it "records the decision without a signal when the run's workflow is gone" do
    store.update_run("run_1", status: "succeeded")
    post_json "/appa/authority", body, bearer(token)
    decision = { "request_id" => request_id, "approved" => false, "approver" => "u1" }.to_json
    post_json "/runs/run_1/signals/approval", decision, bearer("api-secret")
    expect(response).to have_http_status(:accepted)
    expect(store.find_approval(request_id).decision.approved).to be(false)
  end

  it "answers 400 for a malformed consult and 404 for a run it does not know" do
    post_json "/appa/authority", "[]", bearer(token)
    expect(response).to have_http_status(:bad_request)
    post_json "/appa/authority", body, bearer(Fleet::AppaIdentity.run_token("appa-secret", "run_x"))
    expect(response).to have_http_status(:not_found)
  end

  it "rate-limits the appa source" do
    allow(Fleet::Gateway::Runtime.rate_limiter).to receive(:allow?).with("appa").and_return(false)
    post_json "/appa/authority", body, bearer(token)
    expect(response).to have_http_status(:too_many_requests)
  end
end

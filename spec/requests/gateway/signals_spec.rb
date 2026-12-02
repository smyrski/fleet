# typed: false
# frozen_string_literal: true

require "support/gateway_requests"

RSpec.describe "POST /runs/:run_id/signals/:name", type: :request do
  include_context "with the gateway runtime"

  let(:payload) { { "request_id" => "ap1", "decision" => "approve", "approver" => "u1" }.to_json }

  # A run the gateway started, so its row names the workflow and its namespace.
  define_method(:start_run) do
    register_agent
    stub_start
    post_json "/api/runs", { "team" => "payments", "agent" => "k8s-alert-triage", "dedupe_key" => "k" }.to_json,
              bearer("api-secret")
    json["run_id"]
  end

  it "requires the api bearer token and a known signal name" do
    run_id = start_run
    post_json "/runs/#{run_id}/signals/approval", payload
    expect(response).to have_http_status(:unauthorized)
    post_json "/runs/#{run_id}/signals/reboot", payload, bearer("api-secret")
    expect(response).to have_http_status(:bad_request)
    expect(json["error"]).to eq("unsupported signal reboot")
  end

  it "forwards the body as the signal argument to the run's workflow" do
    run_id = start_run
    stub_signal
    post_json "/runs/#{run_id}/signals/approval", payload, bearer("api-secret")
    expect(response).to have_http_status(:accepted)
    expect(json).to eq("run_id" => run_id, "workflow_id" => "agent:payments/k8s-alert-triage:k",
                       "signal" => "approval", "delivered" => true)
    expect(client).to have_received(:workflow_handle).with("agent:payments/k8s-alert-triage:k")
    expect(handle).to have_received(:signal).with("approval", JSON.parse(payload))
  end

  it "leaves a workflow-raised approval row to the workflow, which records the decision it applies" do
    run_id = start_run
    stub_signal
    request = Fleet::Contracts::ApprovalRequest.new(id: "#{run_id}:1:c1", run_id: run_id, turn: 1, reason: "write",
                                                    call: Fleet::Contracts::ToolCall.new(id: "c1", name: "shell"),
                                                    expires_at: "2026-11-01T00:30:00Z")
    store.record_approval(Fleet::Registry::ApprovalRecord.new(request: request, created_at: "2026-11-01T00:00:00Z"))
    decision = { "request_id" => "#{run_id}:1:c1", "approved" => true, "approver" => "u1" }
    post_json "/runs/#{run_id}/signals/approval", decision.to_json, bearer("api-secret")
    expect(response).to have_http_status(:accepted)
    expect(handle).to have_received(:signal).with("approval", decision)
    expect(store.find_approval("#{run_id}:1:c1").decision).to be_nil

    post_json "/runs/#{run_id}/signals/approval", "[1]", bearer("api-secret")
    expect(handle).to have_received(:signal).with("approval", [1])
  end

  it "finds the workflow from the run row alone, with no trigger_accepted audit event" do
    run_id = start_run
    Registry::AuditEvent.where(run_id: run_id, kind: "trigger_accepted").delete_all
    stub_signal
    post_json "/runs/#{run_id}/signals/cancel", "{}", bearer("api-secret")
    expect(response).to have_http_status(:accepted)
    expect(client).to have_received(:workflow_handle).with(store.get_run(run_id).workflow_id)
    expect(store.audit_for_run(run_id).map { |e| [e.kind, e.actor, e.detail["signal"]] })
      .to include(["run.signaled", "api", "cancel"])
  end

  it "does not signal a finished run (its workflow id may be a later run's) or one in another namespace" do
    run_id = start_run
    stub_signal
    store.update_run(run_id, { status: "succeeded" })
    post_json "/runs/#{run_id}/signals/cancel", "{}", bearer("api-secret")
    expect(response).to have_http_status(:not_found)
    expect(json["error"]).to eq("run #{run_id} is succeeded")

    store.update_run(run_id, { status: "running", workflow_namespace: "fleet-test" })
    post_json "/runs/#{run_id}/signals/cancel", "{}", bearer("api-secret")
    expect(json["error"]).to eq("run #{run_id} runs in Temporal namespace fleet-test, not default")
    expect(handle).not_to have_received(:signal)
  end

  it "sends an empty object when the body is blank" do
    run_id = start_run
    stub_signal
    post_json "/runs/#{run_id}/signals/pause", "", bearer("api-secret")
    expect(response).to have_http_status(:accepted)
    expect(handle).to have_received(:signal).with("pause", {})
  end

  it "answers 404 for unknown runs, runs without a workflow, and finished workflows" do
    post_json "/runs/run_x/signals/cancel", "{}", bearer("api-secret")
    expect(response).to have_http_status(:not_found)
    expect(json["error"]).to eq("unknown run run_x")

    store.create_run(Factories.run_record(run_id: "run_manual"))
    post_json "/runs/run_manual/signals/cancel", "{}", bearer("api-secret")
    expect(response).to have_http_status(:not_found)
    expect(json["error"]).to eq("run run_manual has no workflow")

    run_id = start_run
    stub_signal(delivered: false)
    post_json "/runs/#{run_id}/signals/cancel", "{}", bearer("api-secret")
    expect(response).to have_http_status(:not_found)
    expect(json["error"]).to eq("workflow for run #{run_id} is not running")
  end
end

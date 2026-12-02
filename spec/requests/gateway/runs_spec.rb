# typed: false
# frozen_string_literal: true

require "support/gateway_requests"

RSpec.describe "run API", type: :request do
  include_context "with the gateway runtime"

  let(:body) { { "team" => "payments", "agent" => "k8s-alert-triage", "input" => { "text" => "hi" } }.to_json }

  describe "POST /api/runs" do
    before { register_agent }

    it "requires the api bearer token" do
      post_json "/api/runs", body
      expect(response).to have_http_status(:unauthorized)
      post_json "/api/runs", body, signed(body, "api-secret")
      expect(response).to have_http_status(:unauthorized)
    end

    it "starts a parallel run keyed by the event id with a service caller by default" do
      stub_start
      post_json "/api/runs", body, bearer("api-secret")
      expect(response).to have_http_status(:accepted)
      expect(json).to include("started" => true, "trigger_id" => a_string_starting_with("evt_"))
      expect(json["workflow_id"]).to eq("agent:payments/k8s-alert-triage:#{json['trigger_id']}")
      event = store.trigger_events.first.event
      expect(event.source).to eq("api")
      expect(event.payload).to eq("text" => "hi")
      expect(event.caller.to_h).to eq("type" => "service", "id" => "api")
    end

    it "honours an explicit dedupe key and caller" do
      stub_start
      explicit = JSON.parse(body).merge("dedupe_key" => "ticket-7", "caller" => { "type" => "user", "id" => "u1" })
      post_json "/api/runs", explicit.to_json, bearer("api-secret")
      expect(json["workflow_id"]).to eq("agent:payments/k8s-alert-triage:ticket-7")
      expect(store.trigger_events.first.event.caller.to_h).to eq("type" => "user", "id" => "u1")
      expect(store.audit_for_run(json["run_id"]).first.actor).to eq("user:u1")
    end

    it "validates the body" do
      post_json "/api/runs", "", bearer("api-secret")
      expect(response).to have_http_status(:bad_request)
      post_json "/api/runs", '{"team": "payments"}', bearer("api-secret")
      expect(response).to have_http_status(:bad_request)
      expect(json["error"]).to eq("team and agent are required strings")
      post_json "/api/runs", JSON.parse(body).merge("input" => "no").to_json, bearer("api-secret")
      expect(response).to have_http_status(:bad_request)
      expect(json["error"]).to eq("input must be an object")
    end

    it "defaults input to an empty object and ignores a blank dedupe key or malformed caller" do
      stub_start
      post_json "/api/runs", { "team" => "payments", "agent" => "k8s-alert-triage", "dedupe_key" => "",
                               "caller" => "me" }.to_json, bearer("api-secret")
      expect(response).to have_http_status(:accepted)
      event = store.trigger_events.first.event
      expect(event.payload).to eq({})
      expect(event.dedupe_key).to eq(event.id)
      expect(event.caller.id).to eq("api")
    end

    it "applies the api trigger's own max_parallel, not one from the request" do
      register_agent(triggers: [{ "type" => "api", "concurrency" => { "max_parallel" => 1 } }])
      stub_start
      post_json "/api/runs", body, bearer("api-secret")
      expect(response).to have_http_status(:accepted)
      widened = JSON.parse(body).merge("max_parallel" => 5, "concurrency" => { "max_parallel" => 5 })
      post_json "/api/runs", widened.to_json, bearer("api-secret")
      expect(response).to have_http_status(:service_unavailable)
      expect(json["error"]).to eq("max_parallel (1) reached for payments/k8s-alert-triage")
    end

    it "answers 404 for unknown agents" do
      post_json "/api/runs", JSON.parse(body).merge("agent" => "nope").to_json, bearer("api-secret")
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /runs/:run_id" do
    it "returns the run record or 404, behind the api bearer token" do
      store.create_run(Factories.run_record(run_id: "run_1"))
      get "/runs/run_1"
      expect(response).to have_http_status(:unauthorized)
      get "/runs/run_1", headers: bearer("api-secret")
      expect(response).to have_http_status(:ok)
      expect(json).to include("run_id" => "run_1", "status" => "running",
                              "agent" => { "team" => "payments", "name" => "k8s-alert-triage" })
      get "/runs/run_missing", headers: bearer("api-secret")
      expect(response).to have_http_status(:not_found)
      expect(json["error"]).to eq("unknown run run_missing")
    end
  end
end

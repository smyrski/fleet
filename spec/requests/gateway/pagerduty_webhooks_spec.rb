# typed: false
# frozen_string_literal: true

require "support/gateway_requests"
require "support/pagerduty_fixtures"

RSpec.describe "PagerDuty webhook ingress", type: :request do
  include_context "with the gateway runtime"

  let(:secrets) do
    { "api" => "api-secret", "pagerduty" => "pd-shared", "pagerduty:payments/k8s-alert-triage" => "pd-own" }
  end
  let(:path) { "/webhooks/pagerduty/payments/k8s-alert-triage" }
  let(:workflow_id) { "agent:payments/k8s-alert-triage:pagerduty:Q2HSEC0VK4XUN2" }

  define_method(:deliver) do |name, secret: "pd-own", agent_path: path, **overrides|
    body = JSON.generate(PagerdutyFixtures.load(name, **overrides))
    post_json agent_path, body, { "X-PagerDuty-Signature" => Fleet::Gateway::Pagerduty.sign(body, secret) }
  end

  before { register_agent(triggers: [{ "type" => "pagerduty", "urgencies" => ["high"] }]) }

  it "rejects a missing or wrong signature, and the shared secret when the agent has its own" do
    body = JSON.generate(PagerdutyFixtures.load("incident_triggered"))
    post_json path, body
    expect(response).to have_http_status(:unauthorized)
    expect(json).to eq("error" => "unauthorized")
    deliver("incident_triggered", secret: "pd-shared")
    expect(response).to have_http_status(:unauthorized)
    post_json path, body, { "Authorization" => "Bearer pd-own" }
    expect(response).to have_http_status(:unauthorized)
    expect(store.trigger_events).to be_empty
  end

  it "starts a critical run for a signed triggered incident, keyed by the incident" do
    stub_start
    deliver("incident_triggered")
    expect(response).to have_http_status(:accepted)
    expect(json).to include("started" => true, "workflow_id" => workflow_id)
    run = store.get_run(json["run_id"])
    expect(run.status).to eq("pending")
    trigger = store.trigger_events.first
    expect(trigger.event).to have_attributes(source: "pagerduty", priority: "critical",
                                             dedupe_key: "pagerduty:Q2HSEC0VK4XUN2")
    expect(store.audit_for_run(run.run_id).first.detail).to include("priority" => "critical", "source" => "pagerduty")
    expect(client).to have_received(:start_workflow) do |_workflow, input, **options|
      expect(input["trigger"]["payload"]["incident"]).to include("number" => 4211, "urgency" => "high")
      expect(options).to include(id: workflow_id)
    end
  end

  it "answers a redelivery of the same event with the run it already started" do
    stub_start
    deliver("incident_triggered")
    first = json["run_id"]
    deliver("incident_triggered")
    expect(response).to have_http_status(:ok)
    expect(json).to include("run_id" => first, "duplicate" => true)
    expect(client).to have_received(:start_workflow).once
  end

  it "signals follow-up events to the incident's workflow" do
    stub_signal
    deliver("incident_acknowledged")
    expect(response).to have_http_status(:ok)
    expect(json).to include("signaled" => true, "workflow_id" => workflow_id)
    expect(handle).to have_received(:signal)
      .with("trigger_update", hash_including("event" => hash_including("event_type" => "incident.acknowledged")))
    expect(store.runs_for_agent(Factories.agent_ref)).to be_empty
  end

  it "ignores a triggered incident the filters do not match, with the reason recorded" do
    deliver("incident_triggered", data: { "urgency" => "low" })
    expect(response).to have_http_status(:ok)
    expect(json).to include("ignored" => true, "reason" => "urgency low is not in urgencies")
    expect(store.trigger_events.map(&:reason)).to eq(["urgency low is not in urgencies"])
  end

  it "answers a ping 200 with the shared secret for an agent without its own" do
    register_agent(name: "db-triage", triggers: [{ "type" => "pagerduty" }])
    deliver("pagey_ping", secret: "pd-shared", agent_path: "/webhooks/pagerduty/payments/db-triage")
    expect(response).to have_http_status(:ok)
    expect(json).to eq("ping" => true, "event_type" => "pagey.ping")
    expect(store.trigger_events).to be_empty
  end

  it "rejects a body without an event, and 404s for an agent with no version" do
    body = JSON.generate({ "messages" => [] })
    post_json path, body, { "X-PagerDuty-Signature" => Fleet::Gateway::Pagerduty.sign(body, "pd-own") }
    expect(response).to have_http_status(:bad_request)
    expect(json["error"]).to eq("pagerduty payload must contain an event object")
    deliver("incident_triggered", secret: "pd-shared", agent_path: "/webhooks/pagerduty/payments/nobody")
    expect(response).to have_http_status(:not_found)
  end

  it "rate limits the pagerduty source" do
    Fleet::Gateway::Runtime.rate_limiter = Fleet::Gateway::RateLimiter.new(per_minute: 1)
    deliver("pagey_ping")
    deliver("pagey_ping")
    expect(response).to have_http_status(:too_many_requests)
    expect(json["error"]).to eq("rate limit exceeded for pagerduty")
  end
end

# typed: false
# frozen_string_literal: true

require "support/gateway_requests"

RSpec.describe "rollout API", type: :request do
  include_context "with the gateway runtime"

  let(:agent) { Factories.agent_ref }
  let(:base) { "/api/agents/payments/k8s-alert-triage" }
  let(:canary) { Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: 20) }

  define_method(:version) do |hash|
    Fleet::Registry::AgentVersionRecord.new(team: agent.team, name: agent.name, bundle_hash: hash,
                                            bundle_uri: "x.tar", plan: Factories.run_plan(bundle_hash: hash),
                                            created_at: "2026-11-08T00:00:00Z")
  end

  define_method(:start_canary) do
    manager = Fleet::Rollout::Manager.new(store: store)
    manager.deploy(version("sha256:v1"), Fleet::Registry::RolloutSpec.new)
    manager.deploy(version("sha256:v2"), canary)
  end

  it "requires the api bearer token" do
    get "#{base}/rollout"
    expect(response).to have_http_status(:unauthorized)
    post_json "#{base}/rollout/promote", "{}", bearer("am-secret")
    expect(response).to have_http_status(:unauthorized)
  end

  it "404s for an agent with no version and no rollout" do
    get "#{base}/rollout", headers: bearer("api-secret")
    expect(response).to have_http_status(:not_found)
  end

  it "shows the active version, the canary with both arms' measures, and the history" do
    rollout = start_canary
    get "#{base}/rollout", headers: bearer("api-secret")
    expect(response).to have_http_status(:ok)
    expect(json).to include("agent" => "payments/k8s-alert-triage", "active_bundle_hash" => "sha256:v1")
    expect(json["rollout"]).to include("decision" => "hold", "reason" => "0 of 10 canary runs finished",
                                       "eval_passed" => false)
    expect(json.dig("rollout", "rollout", "id")).to eq(rollout.id)
    expect(json.dig("rollout", "candidate")).to include("bundle_hash" => "sha256:v2", "finished" => 0)
    expect(json["history"].pluck("status")).to eq(["active"])
  end

  it "promotes and rolls back by hand, naming the caller, and 409s without a canary" do
    start_canary
    post_json "#{base}/rollout/promote", { "actor" => " alice ", "reason" => "looks good" }.to_json,
              bearer("api-secret")
    expect(response).to have_http_status(:ok)
    expect(json["rollout"]).to include("status" => "promoted", "actor" => "api:alice", "reason" => "looks good")
    expect(json["active_bundle_hash"]).to eq("sha256:v2")
    get "#{base}/rollout", headers: bearer("api-secret")
    expect(json["rollout"]).to be_nil

    post_json "#{base}/rollout/rollback", "{}", bearer("api-secret")
    expect(response).to have_http_status(:conflict)
    expect(json["error"]).to include("no active canary")

    Fleet::Rollout::Manager.new(store: store).deploy(version("sha256:v3"), canary)
    post_json "#{base}/rollout/rollback", { "reason" => 7 }.to_json, bearer("api-secret")
    expect(json["rollout"]).to include("status" => "rolled_back", "actor" => "api", "reason" => "manual rollback")
    expect(json["active_bundle_hash"]).to eq("sha256:v2")
  end

  it "pins a registered version and rejects a missing or unknown one" do
    start_canary
    post_json "#{base}/pin", { "bundle_hash" => "sha256:v2", "actor" => "oncall" }.to_json, bearer("api-secret")
    expect(response).to have_http_status(:ok)
    expect(json).to eq("agent" => "payments/k8s-alert-triage", "active_bundle_hash" => "sha256:v2")
    expect(store.find_agent_version(agent).bundle_hash).to eq("sha256:v2")
    post_json "#{base}/pin", "{}", bearer("api-secret")
    expect(response).to have_http_status(:bad_request)
    post_json "#{base}/pin", { "bundle_hash" => "sha256:nope" }.to_json, bearer("api-secret")
    expect(response).to have_http_status(:not_found)
  end
end

# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "canary rollouts in the web UI", type: :request do
  include_context "with the ui runtime"

  let(:agent) { Factories.agent_ref }
  let(:page) { "/ui/agents/payments/k8s-alert-triage" }

  define_method(:version) do |hash|
    Fleet::Registry::AgentVersionRecord.new(team: agent.team, name: agent.name, bundle_hash: hash,
                                            bundle_uri: "x.tar", plan: Factories.run_plan(bundle_hash: hash),
                                            created_at: "2026-11-08T00:00:00Z")
  end

  define_method(:start_canary) do |spec = Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: 20)|
    manager = Fleet::Rollout::Manager.new(store: store)
    manager.deploy(version("sha256:v1"), Fleet::Registry::RolloutSpec.new)
    manager.deploy(version("sha256:v2"), spec)
  end

  it "shows no canary panel without an active rollout" do
    start_canary
    Fleet::Rollout::Manager.new(store: store).promote(agent, actor: "x")
    get page, headers: as_alice
    expect(response.body).not_to include("<h2>Canary</h2>")
    expect(response.body).to include("promoted by x").and include("<td>inactive</td>").and include("<td>active</td>")
    expect(response.body).not_to include("canary candidate")
  end

  it "shows the canary, both arms and the next decision, with the eval gate when required" do
    rollout = start_canary(Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: 20, require_eval: true,
                                                            auto: false))
    get page, headers: as_alice
    body = response.body
    expect(body).to include("Canary", rollout.id, "20% of triggers go to", "sha256:v2", "Decided by hand only")
    expect(body).to include("<td>canary candidate</td>", "<td>active</td>", "20% → sha256:v2")
    expect(body).to include("next: <strong>hold</strong> (0 of 10 canary runs finished)")
    expect(body).to include("Replay eval of the candidate: not passed yet.")
    expect(body).to include("/ui/agents/payments/k8s-alert-triage/rollout/promote", "Roll back")
  end

  it "says so when the required eval passed and when decisions are automatic" do
    start_canary(Fleet::Registry::RolloutSpec.new(strategy: "canary", require_eval: true))
    allow(store.releases).to receive(:eval_passed?).and_return(true)
    get page, headers: as_alice
    expect(response.body).to include("Decided automatically", "Replay eval of the candidate: passed.")
  end

  it "promotes and rolls back as the signed-in user and flashes the outcome" do
    rollout = start_canary
    post "#{page}/rollout/promote", headers: as_alice
    expect(response).to redirect_to(page)
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Rollout #{rollout.id} promoted by alice.")
    expect(store.releases.rollouts(agent).first.actor).to eq("ui:alice")
    expect(store.find_agent_version(agent).bundle_hash).to eq("sha256:v2")

    post "#{page}/rollout/rollback", headers: as_alice
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Not decided: agent payments/k8s-alert-triage has no active canary.")

    second = Fleet::Rollout::Manager.new(store: store).deploy(version("sha256:v3"),
                                                              Fleet::Registry::RolloutSpec.new(strategy: "canary"))
    post "#{page}/rollout/rollback", headers: as_alice
    follow_redirect!(headers: as_alice)
    expect(response.body).to include("Rollout #{second.id} rolled back by alice.")
  end

  it "404s an unknown decision and 403s another team" do
    start_canary
    post "#{page}/rollout/explode", headers: as_alice
    expect(response).to have_http_status(:not_found)
    post "#{page}/rollout/promote", headers: as_oidc("mallory@example.com", ["infra"])
    expect(response).to have_http_status(:forbidden)
    expect(store.releases.active_rollout(agent)).not_to be_nil
  end
end

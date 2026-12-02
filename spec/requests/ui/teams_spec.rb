# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "GET /ui/teams/:team", type: :request do
  include_context "with the ui runtime"

  it "requires authentication and shows the empty state" do
    get "/ui/teams/payments"
    expect(response).to have_http_status(:unauthorized)
    get "/ui/teams/payments", headers: as_alice
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("No cost records this month.").and include("No per-model breakdown available.")
    expect(response.body).to include("No runs.")
  end

  it "shows team totals, spend per agent against its monthly quota, spend per model, and recent runs" do
    plan = Factories.run_plan(quotas: Fleet::Contracts::QuotaSpec.new(monthly_usd_micros: 4_000_000))
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                   bundle_uri: "payments/k8s-alert-triage.tar", plan: plan, created_at: now
                                 ))
    nightly = Factories.agent_ref(name: "nightly")
    seed_run(run_id: "run_1", status: "succeeded", finished_at: now)
    cost("run_1", 1, cost_usd_micros: 500_000)
    cost("run_1", 2, cost_usd_micros: 500_000, model: "claude-haiku-5-5")
    cost("run_2", 1, cost_usd_micros: 49, agent: nightly)
    cost("run_3", 1, cost_usd_micros: 7_000_000, agent: Factories.agent_ref(team: "infra", name: "reaper"))

    get "/ui/teams/payments", headers: as_alice
    body = response.body
    expect(body).to include("Team payments").and include("$1.0000").and include("25% of $4.0000")
    expect(body).to include("payments/nightly").and include("$0.0000").and include("no monthly quota")
    expect(body).to include("anthropic/claude-haiku-5-5").and include("anthropic/claude-sonnet-5-5")
    expect(body).to include("run_1")
    expect(body).not_to include("$7.0000")
  end

  it "says when the team has no team quota and no refused triggers" do
    get "/ui/teams/payments", headers: as_alice
    expect(response.body).to include("No team quota.").and include("No refused triggers.")
  end

  describe "with a team cap" do
    define_method(:cap) do |**fields|
      teams = { "payments" => Fleet::Gateway::TeamCap.new(**fields) }
      Fleet::Gateway::Runtime.config = Fleet::Gateway::Config.new(team_caps: Fleet::Gateway::TeamCaps.new(teams: teams))
    end

    define_method(:reserve) do |run_id, micros, agent: Factories.agent_ref|
      store.reserve_quota(agent: agent, run_id: run_id, amount_usd_micros: micros, daily_cap_micros: nil,
                          monthly_cap_micros: nil, now: Time.current.utc.iso8601)
    end

    define_method(:refuse) do |id, reason, received_at:|
      event = Factories.trigger_event(id: id, received_at: received_at, agent: Factories.agent_ref(name: "nightly"),
                                      source: "alertmanager")
      store.record_trigger_event(Fleet::Registry::TriggerEventRecord.new(event: event, accepted: false, reason: reason))
    end

    it "shows the team's ledger use against its caps in whole percent, and its refused triggers newest first" do
      cap(daily_usd_micros: 2_500_000, monthly_usd_micros: 3_000_000)
      reserve("run_a", 2_000_000)
      reserve("run_b", 1_000_000, agent: Factories.agent_ref(name: "nightly"))
      store.settle_quota(run_id: "run_a", actual_usd_micros: 1_999_999)
      reserve("run_c", 7_000_000, agent: Factories.agent_ref(team: "infra", name: "reaper"))
      reason = "quota_exceeded: team payments daily quota $2.500000 exceeded: $2.999999 used, $1.000000 requested"
      refuse("evt_old", "max_parallel (2) reached for payments/nightly", received_at: "2026-10-30T00:00:00Z")
      refuse("evt_new", reason, received_at: "2026-10-31T00:00:00Z")

      get "/ui/teams/payments", headers: as_alice
      body = response.body
      quota = body[%r{<table class="team-quota">.*?</table>}m]
      expect(quota).to include("<td>Today</td><td class=\"num\">$3.0000</td><td>119% of $2.5000</td>")
      expect(quota).to include("<td>This month</td><td class=\"num\">$3.0000</td><td>99% of $3.0000</td>")
      expect(body).to include("Critical triggers start past the team cap.")
      refusals = body[%r{<table class="refusals">.*?</table>}m]
      expect(refusals).to include(reason).and include("payments/nightly").and include("alertmanager")
      expect(refusals.index(reason)).to be < refusals.index("max_parallel (2)")
    end

    it "shows a missing window as uncapped, a zero cap as amounts, and when critical triggers are refused too" do
      cap(daily_usd_micros: 0, critical_bypass: false)
      reserve("run_a", 250_000)
      get "/ui/teams/payments", headers: as_alice
      expect(response.body).to include("$0.2500 of $0.0000").and include("no cap")
      expect(response.body).to include("Critical triggers are refused at the team cap too.")
    end
  end

  it "shows a zero monthly quota as an amount" do
    plan = Factories.run_plan(quotas: Fleet::Contracts::QuotaSpec.new(monthly_usd_micros: 0))
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                   bundle_uri: "payments/k8s-alert-triage.tar", plan: plan, created_at: now
                                 ))
    cost("run_1", 1, cost_usd_micros: 250_000)
    get "/ui/teams/payments", headers: as_alice
    expect(response.body).to include("$0.2500 of $0.0000")
  end
end

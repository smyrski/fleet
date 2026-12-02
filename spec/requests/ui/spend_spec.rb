# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "GET /ui/spend", type: :request do
  include_context "with the ui runtime"

  it "requires authentication and shows the empty state" do
    get "/ui/spend"
    expect(response).to have_http_status(:unauthorized)
    get "/ui/spend", headers: as_alice
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("No cost records this month.")
  end

  it "rolls the ledger up per team and per agent for today and the month" do
    infra = Factories.agent_ref(team: "infra", name: "reaper")
    cost("run_1", 1, cost_usd_micros: 500_000)
    cost("run_1", 2, cost_usd_micros: 250_000, created_at: Time.current.beginning_of_month.iso8601)
    cost("run_2", 1, cost_usd_micros: 1_000_000, agent: infra)
    cost("run_3", 1, cost_usd_micros: 9_000_000, agent: infra, created_at: "2020-01-01T00:00:00Z")
    payments_today = Time.current.day == 1 ? 0.75 : 0.5

    get "/ui/spend", headers: as_alice
    body = response.body
    expect(body).to include("infra/reaper").and include("payments/k8s-alert-triage")
    expect(body).to include(format("$%.4f", payments_today)).and include("$0.7500").and include("$1.0000")
    expect(body).to include(format("$%.4f", payments_today + 1.0)).and include("$1.7500")
    expect(body).not_to include("$9.0000")
    expect(body).not_to include("$10.0000")
  end
end

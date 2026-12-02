# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "GET /ui", type: :request do
  include_context "with the ui runtime"

  it "shows zeros and the empty run list on a fresh registry" do
    get "/ui", headers: as_alice
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("active runs").and include("$0.0000").and include("No runs.")
  end

  it "counts active runs, pending approvals, active agents, and today's spend" do
    register_agent
    seed_run(run_id: "run_a", status: "running")
    seed_run(run_id: "run_b", status: "succeeded", finished_at: now)
    record_approval(approval_request("run_a"))
    cost("run_a", 1, cost_usd_micros: 250_000)
    cost("run_b", 1, cost_usd_micros: 1_000_000, created_at: "2020-01-01T00:00:00Z")
    get "/ui", headers: as_alice
    body = response.body
    expect(body).to include('<div class="value">1</div>').and include("$0.2500")
    expect(body).to include("run_a").and include("run_b")
    expect(body.scan('<div class="value">1</div>').size).to eq(3)
  end
end

# typed: false
# frozen_string_literal: true

require "support/gateway_requests"

RSpec.describe "chargeback API", type: :request do
  include_context "with the gateway runtime"

  let(:api) { bearer("api-secret") }

  before do
    Fleet::Gateway::Runtime.config = Fleet::Gateway::Config.new(
      webhook_secrets: secrets, cost_centers: Fleet::Chargeback::CostCenters.new(teams: { "payments" => "CC-1" })
    )
    store.create_run(Factories.run_record(run_id: "r1"))
    store.create_run(Factories.run_record(run_id: "r2", agent: Factories.agent_ref(team: "search", name: "idx"),
                                          lineage: Factories.lineage(root_run_id: "r2")))
    [["r1", "payments", 1_500_000, "2026-09-10T00:00:00Z"], ["r2", "search", 25, "2026-09-11T00:00:00Z"]]
      .each do |run_id, team, micros, at|
      store.record_cost(Fleet::Registry::CostRecord.new(
                          run_id: run_id, turn: 1, agent: Factories.agent_ref(team: team, name: "x"),
                          root_run_id: run_id, provider: "anthropic", model: "m",
                          usage: Fleet::Contracts::Usage.new, cost_usd_micros: micros, created_at: at
                        ))
    end
  end

  it "requires the api bearer token" do
    get "/api/chargeback/statements?period=2026-09"
    expect(response).to have_http_status(:unauthorized)
    post_json "/api/chargeback/periods/2026-09/close", "{}", bearer("am-secret")
    expect(response).to have_http_status(:unauthorized)
  end

  it "previews an open month, narrowed to teams, as JSON or CSV" do
    get "/api/chargeback/statements?period=2026-09&team=payments,%20", headers: api
    expect(response).to have_http_status(:ok)
    expect(json).to include("status" => "open", "period" => "2026-09", "total_usd_micros" => 1_500_000,
                            "reconciled" => true)
    expect(json["statements"].pluck("team")).to eq(["payments"])
    get "/api/chargeback/statements.csv?period=2026-09", headers: api
    expect(response.media_type).to eq("text/csv")
    expect(response.headers["Content-Disposition"]).to include("fleet-chargeback-2026-09-open.csv")
    expect(response.body.split("\r\n").size).to eq(3)
    expect(response.body).to include(",payments,CC-1,false,", ",1500000,1.500000")
  end

  it "answers a date range live and refuses a bad window or format" do
    get "/api/chargeback/statements?from=2026-09-11&to=2026-09-12&format=csv", headers: api
    expect(response.headers["Content-Disposition"]).to include("fleet-chargeback-2026-09-11_2026-09-12-range.csv")
    expect(response.body).to include(",search,,true,")
    get "/api/chargeback/statements?from=2026-09-11", headers: api
    expect(response).to have_http_status(:bad_request)
    expect(json["error"]).to eq("give period=YYYY-MM, or from and to")
    get "/api/chargeback/statements?from=2026-09-12&to=2026-09-11", headers: api
    expect(json["error"]).to include("the range is empty")
    get "/api/chargeback/statements?period=2026-09&format=xml", headers: api
    expect(json["error"]).to eq("format must be json or csv")
    get "/api/chargeback/statements?period=Sept", headers: api
    expect(response).to have_http_status(:bad_request)
  end

  it "closes a month once, naming the caller, and lists closed months" do
    post_json "/api/chargeback/periods/2026-09/close", JSON.generate("actor" => "alice"), api
    expect(response).to have_http_status(:created)
    expect(json).to include("status" => "closed", "closed_by" => "api:alice", "total_usd_micros" => 1_500_025)
    post_json "/api/chargeback/periods/2026-09/close", "", api
    expect(response).to have_http_status(:ok)
    expect(json["closed_by"]).to eq("api:alice")
    get "/api/chargeback/periods", headers: api
    expect(json["periods"].pluck("period", "statements", "total_usd_micros")).to eq([["2026-09", 2, 1_500_025]])
    get "/api/chargeback/statements?period=2026-09", headers: api
    expect(json["status"]).to eq("closed")
  end

  it "409s a month that may not close yet and 400s a malformed one" do
    post_json "/api/chargeback/periods/2999-01/close", "{}", api
    expect(response).to have_http_status(:conflict)
    expect(json["error"]).to include("has not ended")
    post_json "/api/chargeback/periods/2026-00/close", "{}", api
    expect(response).to have_http_status(:bad_request)
    post_json "/api/chargeback/periods/2026-10/close", JSON.generate("actor" => " "), api
    expect(response).to have_http_status(:conflict)
    expect(json["error"]).to eq("2026-09 holds unbilled spend and is not closed: close it before 2026-10")
  end

  it "needs the Postgres registry" do
    Fleet::Gateway::Runtime.store = Fleet::Registry::MemoryStore.new
    get "/api/chargeback/periods", headers: api
    expect(response).to have_http_status(:not_implemented)
    expect(json["error"]).to eq("chargeback needs the Postgres registry")
  end
end

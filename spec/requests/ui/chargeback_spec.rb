# typed: false
# frozen_string_literal: true

require "support/ui_requests"

RSpec.describe "GET /ui/chargeback", type: :request do
  include_context "with the ui runtime"

  let(:month) { Time.now.utc.strftime("%Y-%m") }

  before do
    Fleet::Gateway::Runtime.config = Fleet::Gateway::Config.new(
      webhook_secrets: secrets, cost_centers: Fleet::Chargeback::CostCenters.new(teams: { "payments" => "CC-77" })
    )
    seed_run(run_id: "run_1")
    seed_run(run_id: "run_2", agent: Factories.agent_ref(team: "infra", name: "reaper"),
             lineage: Factories.lineage(root_run_id: "run_2"))
    cost("run_1", 1, cost_usd_micros: 1_234_567, created_at: "2026-09-03T00:00:00Z")
    cost("run_2", 1, cost_usd_micros: 900, agent: Factories.agent_ref(team: "infra", name: "reaper"),
                     created_at: "2026-09-04T00:00:00Z")
  end

  it "requires authentication and defaults to this month's open preview" do
    get "/ui/chargeback"
    expect(response).to have_http_status(:unauthorized)
    get "/ui/chargeback", headers: as_alice
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Chargeback #{month}").and include("No spend to charge for #{month}.")
    expect(response.body).to include("Open: a preview").and include("No month has been closed.")
  end

  it "lists every visible team's statement and the closed months" do
    Fleet::Gateway::Runtime.store.chargeback(Fleet::Chargeback::CostCenters.new).close(
      Fleet::Chargeback::Period.parse("2026-09"), actor: "api:alice"
    )
    get "/ui/chargeback?period=2026-09", headers: as_alice
    body = response.body
    expect(body).to include("Closed ").and include("by api:alice").and include("Reconciles with the ledger")
    expect(body).to include("/ui/chargeback/payments?period=2026-09").and include("$1.2346")
    expect(body).to include("/ui/chargeback?period=2026-08").and include("/ui/chargeback?period=2026-10")
    expect(body).to include("<td>2026-09</td>").or include(">2026-09</a>")

    get "/ui/chargeback?period=2026-09", headers: as_oidc("pat@example.com", ["payments"])
    expect(response.body).not_to include("/ui/chargeback/infra")
  end

  it "shows one team's statement by cost center, agent, model and line, and downloads it as CSV" do
    get "/ui/chargeback/infra?period=2026-09", headers: as_alice
    body = response.body
    expect(body).to include("Chargeback: infra, 2026-09").and include("unmapped").and include("reaper")
    expect(body).to include("infra/reaper").and include("anthropic/claude-sonnet-5-5").and include(">900<")

    get "/ui/chargeback/payments?period=2026-09", headers: as_alice
    expect(response.body).to include("<td>CC-77</td>").and include("1234567")

    get "/ui/chargeback/payments.csv?period=2026-09", headers: as_alice
    expect(response.media_type).to eq("text/csv")
    expect(response.headers["Content-Disposition"]).to include("fleet-chargeback-2026-09-payments.csv")
    expect(response.body).to include(",payments,CC-77,false,k8s-alert-triage,")
    expect(response.body).not_to include("infra")
  end

  it "says when a team has nothing for the month, 404s a bad period and 403s another team" do
    get "/ui/chargeback/payments?period=2026-08", headers: as_alice
    expect(response.body).to include("No spend charged to payments for 2026-08.")
    get "/ui/chargeback/payments?period=last", headers: as_alice
    expect(response).to have_http_status(:not_found)
    get "/ui/chargeback/infra?period=2026-09", headers: as_oidc("pat@example.com", ["payments"])
    expect(response).to have_http_status(:forbidden)
  end

  it "flags statements that do not reconcile" do
    report = Fleet::Chargeback::Report.new(status: "open", from: "a", to: "b", ledger_usd_micros: 5)
    helper = Class.new { include Ui::ChargebackHelper }.new
    expect(helper.reconciliation(report)).to eq("Does not reconcile: statements 0, ledger 5 micro-USD.")
  end

  it "needs the Postgres registry" do
    Fleet::Gateway::Runtime.store = Fleet::Registry::MemoryStore.new
    get "/ui/chargeback", headers: as_alice
    expect(response.body).to include("Chargeback needs the Postgres registry.")
    get "/ui/chargeback/payments", headers: as_alice
    expect(response.body).to include("Chargeback needs the Postgres registry.")
  end
end

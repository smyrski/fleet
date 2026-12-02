# typed: false
# frozen_string_literal: true

require "support/ui_requests"

# Design §16 RBAC: OIDC users see their teams' runs, transcripts, approvals, and spend;
# the platform group and the shared-password operator see every team.
RSpec.describe "UI team visibility", type: :request do
  include_context "with the ui runtime"

  let(:infra) { Factories.agent_ref(team: "infra", name: "reaper") }
  let(:payments_user) { as_oidc("pat@example.com", ["payments"]) }

  before do
    register_agent
    register_agent(team: "infra", name: "reaper")
    seed_run(run_id: "run_pay", status: "running")
    seed_run(run_id: "run_infra", agent: infra, status: "waiting_approval")
    record_approval(approval_request("run_pay"))
    record_approval(approval_request("run_infra"))
    cost("run_pay", 1, cost_usd_micros: 250_000)
    cost("run_infra", 1, cost_usd_micros: 2_000_000, agent: infra)
  end

  it "scopes the overview, run list, approvals, agents, and spend to the user's teams" do
    headers = payments_user
    get "/ui", headers: headers
    expect(response.body).to include("$0.2500").and include("run_pay")
    expect(response.body).not_to include("run_infra")
    expect(response.body).to include("pat@example.com").and include("signed in via oidc")

    get "/ui/runs", headers: headers
    expect(response.body).to include("run_pay")
    expect(response.body).not_to include("run_infra")
    expect(response.body).not_to include('<option value="infra"')

    get "/ui/approvals", headers: headers
    expect(response.body).to include("run_pay:1:call_1")
    expect(response.body).not_to include("run_infra:1:call_1")

    get "/ui/agents", headers: headers
    expect(response.body).not_to include("infra/reaper")
    expect(response.body).to include("/ui/runs/run_pay").and include("$0.2500")
    expect(response.body).not_to include("run_infra")
    expect(response.body).not_to include('<option value="infra"')
    expect(response.body).not_to include("$2.0000")
    get "/ui/agents", params: { team: "infra" }, headers: headers
    expect(response.body).to include("No agents match.")

    get "/ui/spend", headers: headers
    expect(response.body).to include("$0.2500")
    expect(response.body).not_to include("$2.0000")
  end

  it "answers 403 for another team's run, signals, approvals, agents, and team page" do
    headers = payments_user
    get "/ui/runs/run_infra", headers: headers
    expect(response).to have_http_status(:forbidden)
    expect(response.body).to include("pat@example.com cannot view team infra")
    post "/ui/runs/run_infra/signals/cancel", headers: headers
    expect(response).to have_http_status(:forbidden)
    get "/ui/approvals/run_infra:1:call_1", headers: headers
    expect(response).to have_http_status(:forbidden)
    post "/ui/approvals/run_infra:1:call_1/decision", params: { decision: "approve" }, headers: headers
    expect(response).to have_http_status(:forbidden)
    get "/ui/agents/infra/reaper", headers: headers
    expect(response).to have_http_status(:forbidden)
    get "/ui/teams/infra", headers: headers
    expect(response).to have_http_status(:forbidden)
    get "/ui/runs/run_pay", headers: headers
    expect(response).to have_http_status(:ok)
  end

  it "lets the platform group see every team" do
    get "/ui/runs", headers: as_oidc("ops@example.com", %w[platform payments])
    expect(response.body).to include("run_pay").and include("run_infra")
    get "/ui/runs/run_infra", headers: as_oidc("ops@example.com", ["platform"])
    expect(response).to have_http_status(:ok)
  end
end

RSpec.describe "UI approval rights", type: :request do
  include_context "with the ui runtime"

  before do
    seed_run(run_id: "run_1", status: "waiting_approval")
    record_approval(approval_request("run_1", approvers: ["@payments-oncall"]))
    record_approval(approval_request("run_1", id: "run_1:2:call_2", approvers: []))
  end

  it "lets only listed approvers decide, by group or by id" do
    get "/ui/approvals/run_1:1:call_1", headers: as_oidc("pat@example.com", ["payments"])
    expect(response.body).to include("Only the listed approvers can decide this request.")
    expect(response.body).not_to include('name="note"')
    post "/ui/approvals/run_1:1:call_1/decision", params: { decision: "approve" },
                                                  headers: as_oidc("pat@example.com", ["payments"])
    expect(response).to have_http_status(:forbidden)
    expect(response.body).to include("pat@example.com is not an approver of run_1:1:call_1")

    stub_signal
    post "/ui/approvals/run_1:1:call_1/decision", params: { decision: "approve" },
                                                  headers: as_oidc("oncall@example.com", %w[payments payments-oncall])
    expect(response).to have_http_status(:see_other)
    get "/ui/approvals/run_1:1:call_1", headers: as_oidc("payments-oncall", ["payments"])
    expect(response.body).to include('name="note"')
  end

  it "lets any team member decide a request without approvers" do
    get "/ui/approvals/run_1:2:call_2", headers: as_oidc("pat@example.com", ["payments"])
    expect(response.body).to include('name="note"')
  end
end

RSpec.describe Ui::ProxyAuthenticator, type: :request do
  include_context "with the ui runtime"

  it "rejects requests without the proxy secret, with a wrong one, or without a user" do
    headers = as_oidc("pat@example.com", ["payments"])
    get "/ui", headers: headers.except("X-Fleet-Proxy-Secret")
    expect(response).to have_http_status(:unauthorized)
    expect(response.headers["WWW-Authenticate"]).to eq('Bearer realm="Fleet"')
    get "/ui", headers: headers.merge("X-Fleet-Proxy-Secret" => "guess")
    expect(response).to have_http_status(:unauthorized)
    get "/ui", headers: headers.merge("X-Forwarded-Email" => " ")
    expect(response).to have_http_status(:unauthorized)
  end

  it "prefers the preferred username, ignores blank groups, and never trusts headers without a secret" do
    headers = as_oidc("pat@example.com", ["payments", " ", "payments"])
    get "/ui", headers: headers.merge("X-Forwarded-Preferred-Username" => "pat")
    expect(response.body).to include(">pat</span>")

    Ui::Runtime.authenticator = described_class.new(secret: " ")
    get "/ui", headers: headers
    expect(response).to have_http_status(:unauthorized)
  end

  it "uses a configured platform group" do
    Ui::Runtime.authenticator = described_class.new(secret: "s", platform_group: "sre-admins")
    get "/ui/teams/infra", headers: { "X-Fleet-Proxy-Secret" => "s", "X-Forwarded-User" => "root",
                                      "X-Forwarded-Groups" => "sre-admins" }
    expect(response).to have_http_status(:ok)
  end

  it "is selected by FLEET_UI_AUTH=oidc" do
    env = { "FLEET_UI_AUTH" => " OIDC ", "FLEET_UI_PROXY_SECRET" => "s" }
    expect(Ui::Runtime.authenticator_from_env(env)).to be_a(described_class)
    expect(Ui::Runtime.authenticator_from_env({})).to be_a(Ui::PasswordAuthenticator)
  end
end

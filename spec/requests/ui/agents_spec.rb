# typed: false
# frozen_string_literal: true

require "support/ui_requests"

# The agent catalog (design §17): the index with search and filters, and the agent page.
RSpec.shared_context "with catalog agents" do
  define_method(:version) do |team, name, plan, **overrides|
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: team, name: name, bundle_hash: "sha256:abc", bundle_uri: "#{team}/#{name}.tar",
                                   plan: plan, created_at: "2026-10-31T00:00:00Z", **overrides
                                 ))
  end

  define_method(:loki_server) do
    Fleet::Contracts::McpServerSpec.new(name: "loki", transport: "streamable",
                                        url: "https://bot:hunter2@loki.internal/mcp",
                                        env: { "LOKI_TOKEN" => "{{ credential.loki-token }}" },
                                        credentials: ["loki-token"])
  end

  define_method(:triage_plan) do |**overrides|
    Factories.run_plan(description: "Triage Kubernetes alerts for payments.", owners: ["@payments-oncall"],
                       mcp_servers: [loki_server],
                       tools: [Factories.tool_schema(server: "loki"),
                               Factories.tool_schema(name: "finish", source: "builtin")], **overrides)
  end

  # A plan that uses every section of the agent page.
  define_method(:full_plan) do
    triage_plan(
      system_prompt: "Platform preamble.\n\n# Agent instructions\n\nYou triage payments alerts.\n\n## Procedure",
      skills: [Fleet::Contracts::SkillRef.new(name: "runbook", description: "Payments runbook", path: "s/r.md")],
      model: Factories.model_spec(primary: "default-smart", fallbacks: ["anthropic/claude-haiku-4-5"]),
      credentials: [Fleet::Contracts::CredentialSpec.new(name: "k8s-admin", engine: "kubernetes", role: "admin",
                                                         ttl_seconds: 600, require_approval: true,
                                                         path: "kubernetes/creds/admin-secret-path"),
                    Fleet::Contracts::CredentialSpec.new(name: "replica", engine: "database",
                                                         target: "postgres://replica.internal/payments")],
      tools: [Factories.tool_schema(name: "k8s__delete_pod", risk: "destructive", requires_approval: true,
                                    idempotent: false, server: "k8s", pinned_arguments: { "namespace" => "payments" }),
              Factories.tool_schema(name: "shell", source: "shell")],
      mcp_servers: [loki_server, Fleet::Contracts::McpServerSpec.new(name: "k8s", transport: "stdio",
                                                                     command: %w[fleet-mcp-k8s --ro])],
      cli_policy: Fleet::Contracts::CliPolicy.new(allow: ["^jq "], deny: ["^jq .*--rawfile"]),
      sandbox: Factories.sandbox_spec(cli: ["jq"], egress: ["loki.internal"]),
      flow_policy: Fleet::Contracts::FlowPolicySpec.new(enforcement: "enforce", sanitizers: ["redact"]),
      taint: Fleet::Contracts::TaintSpec.new(lowers: { "loki__query" => "external" }),
      quotas: Fleet::Contracts::QuotaSpec.new(daily_usd_micros: 20_000_000, monthly_usd_micros: 300_000_000),
      approvals: Fleet::Contracts::ApprovalSpec.new(approvers: %w[alice bob]),
      subagents: Fleet::Contracts::SubagentSpec.new(enabled: true, allowed: ["summarizer", "infra/janitor"],
                                                    budget_share_ppm: 333_333)
    )
  end

  # Triggers with secrets in their settings, which the page must redact.
  define_method(:secret_triggers) do
    [{ "type" => "database", "credential" => "replica", "target" => "postgres://ro:pw@replica/pay",
       "query" => "SELECT 1", "dedupe_key" => "{{ row.id }}" },
     { "type" => "webhook", "secret" => "hunter2", "headers" => { "token" => "abc" } }, { "type" => "api" }]
  end
end

RSpec.describe "GET /ui/agents", type: :request do
  include_context "with the ui runtime"
  include_context "with catalog agents"

  let(:janitor) { Factories.agent_ref(team: "infra", name: "janitor") }

  before do
    version("payments", "k8s-alert-triage", triage_plan, bundle_hash: "sha256:abcdef0123456789",
                                                         triggers: [{ "type" => "alertmanager" },
                                                                    { "type" => "slack", "mention" => "triage" }])
    version("infra", "reaper", Factories.run_plan(agent: Factories.agent_ref(team: "infra", name: "reaper")),
            active: false)
    version("infra", "janitor", Factories.run_plan(agent: janitor, tools: [], model: Factories.model_spec(
      primary: "default-fast"
    )), triggers: [{ "type" => "schedule", "cron" => "0 3 * * *" }])
  end

  it "requires authentication and shows the empty catalog" do
    get "/ui/agents"
    expect(response).to have_http_status(:unauthorized)
    Fleet::Gateway::Runtime.store = Fleet::Registry::MemoryStore.new
    get "/ui/agents", headers: as_alice
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("No active agent versions are registered.")
  end

  it "groups active agents by team with version, canary, triggers, tools, last run, and recent spend" do
    seed_run(run_id: "run_old", started_at: "2026-11-01T00:00:00Z", status: "failed")
    seed_run(run_id: "run_new", started_at: "2026-11-02T00:00:00Z", status: "succeeded")
    seed_run(run_id: "run_tie", started_at: "2026-11-02T00:00:00Z", status: "running", agent: janitor)
    seed_run(run_id: "run_tie_older", started_at: "2026-11-02T00:00:00Z", status: "failed", agent: janitor)
    cost("run_new", 1, cost_usd_micros: 1_250_000)
    cost("run_new", 2, cost_usd_micros: 9_000_000, created_at: 40.days.ago.iso8601)
    cost("run_tie", 1, cost_usd_micros: 30_000, agent: janitor)
    store.releases.deploy(store.find_agent_version(janitor).then do |v|
      Fleet::Registry::AgentVersionRecord.from_hash(v.to_h.merge("bundle_hash" => "sha256:feedface00112233"))
    end, spec: Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: 25), rollout_id: "ro_1", now: now)

    get "/ui/agents", headers: as_alice
    body = response.body
    expect(body).to include("2 of 2 agents")
    expect(body.index('id="team-infra"')).to be < body.index('id="team-payments"')
    expect(body).to include("Triage Kubernetes alerts for payments.").and include("@payments-oncall")
    expect(body).to include("sha256:abcdef012345").and include("alertmanager, slack (triage)")
    expect(body).to include("schedule (0 3 * * *)").and include("25% → sha256:feedface0011")
    expect(body).to include("<td>loki, loki__query</td>")
    expect(body).not_to include("finish")
    expect(body).to include(%(href="/ui/runs/run_new")).and include(%(href="/ui/runs/run_tie_older"))
    expect(body).not_to include("run_old")
    expect(body).to include("$1.2500").and include("$0.0300").and include("Spend (30 days)")
    expect(body).not_to include("infra/reaper")
    expect(body).not_to include(">reaper<")
  end

  it "says when an agent never ran" do
    get "/ui/agents", headers: as_alice
    expect(response.body).to include("never").and include("$0.0000")
  end

  it "searches name, description, owners, triggers, tools, and models, every term must match" do
    {
      "KUBERNETES alerts" => "k8s-alert-triage", "oncall" => "k8s-alert-triage", "schedule" => "janitor",
      "loki__query" => "k8s-alert-triage", "default-fast" => "janitor", "infra/jan" => "janitor"
    }.each do |query, name|
      get "/ui/agents", params: { q: query }, headers: as_alice
      expect(response.body).to include("1 of 2 agents").and(include(">#{name}</a>")), query
    end
    get "/ui/agents", params: { q: "kubernetes janitor" }, headers: as_alice
    expect(response.body).to include("No agents match.").and include(%(href="/ui/agents">Clear</a>))
    expect(response.body).to include('value="kubernetes janitor"')
  end

  it "filters by team, trigger type, and tool or server, offering every visible choice" do
    get "/ui/agents", params: { team: "infra" }, headers: as_alice
    expect(response.body).to include(">janitor</a>").and include('<option value="infra" selected>')
    expect(response.body).not_to include(">k8s-alert-triage</a>")
    get "/ui/agents", params: { trigger: "slack" }, headers: as_alice
    expect(response.body).to include(">k8s-alert-triage</a>").and include('<option value="slack" selected>')
    expect(response.body).not_to include(">janitor</a>")
    get "/ui/agents", params: { tool: "loki", q: " " }, headers: as_alice
    expect(response.body).to include(">k8s-alert-triage</a>").and include('<option value="loki__query" >')
    expect(response.body).not_to include(">janitor</a>")
    expect(response.body).to include('<option value="alertmanager" >').and include('<option value="payments" >')
  end
end

RSpec.describe "GET /ui/agents/:team/:name", type: :request do
  include_context "with the ui runtime"
  include_context "with catalog agents"

  let(:page) { "/ui/agents/payments/k8s-alert-triage" }

  it "renders 404 when the agent has no active version" do
    get "/ui/agents/payments/nobody", headers: as_alice
    expect(response).to have_http_status(:not_found)
    expect(response.body).to include("no active version of agent payments/nobody")
  end

  it "shows the version, its recent runs, and spend today and this month" do
    register_agent
    seed_run(run_id: "run_1", status: "succeeded", finished_at: now)
    seed_run(run_id: "run_2", status: "running", started_at: "2026-11-01T00:00:00Z")
    cost("run_1", 1, cost_usd_micros: 500_000)
    cost("run_1", 2, cost_usd_micros: 250_000, created_at: Time.current.beginning_of_month.iso8601)
    cost("run_1", 3, cost_usd_micros: 4_000_000, created_at: "2020-01-01T00:00:00Z")
    expected_today = Time.current.day == 1 ? 0.75 : 0.5

    get page, headers: as_alice
    body = response.body
    expect(response).to have_http_status(:ok)
    expect(body).to include("payments/k8s-alert-triage").and include("anthropic/claude-sonnet-5-5")
    expect(body).to include(format("$%.4f", expected_today)).and include("$0.7500")
    expect(body).to include("run_1").and include("run_2").and include("<td>read</td>")
    expect(body.index("run_2")).to be < body.index("run_1")
    expect(body).to include("No triggers: runs start only through the API.").and include("No MCP servers.")
    expect(body).to include("No credentials.").and include("Cannot spawn subagents.")
    expect(body).to include("No canary rollouts.").and include("<td>active</td>")
  end

  context "with an agent that uses every section" do
    let(:body) do
      get page, headers: as_alice
      CGI.unescapeHTML(response.body)
    end

    before do
      plan = full_plan
      version("payments", "k8s-alert-triage", plan, bundle_hash: "sha256:v1", created_at: "2026-10-01T00:00:00Z",
                                                    active: false)
      version("payments", "k8s-alert-triage", plan, bundle_hash: "sha256:v2", commit_sha: "0123456789abcdef",
                                                    triggers: secret_triggers)
    end

    it "shows what it does: description, owners, instructions, triggers with secrets redacted, and models" do
      expect(body).to include("Triage Kubernetes alerts for payments.").and include("@payments-oncall")
      expect(body).to include("You triage payments alerts.\n\n## Procedure").and include("runbook</strong>: Payments")
      expect(body).not_to include("Platform preamble.")
      expect(body).to include('{"credential":"replica","target":"postgres://[redacted]@replica/pay"')
      expect(body).to include('"dedupe_key":"{{ row.id }}"').and include('{"secret":"[redacted]","headers":{"token"')
      expect(body).not_to include("hunter2")
      expect(body).not_to include("pw@")
      expect(body).to include("<td>api</td><td class=\"mono\">—</td>")
      expect(body).to include("default-smart → anthropic/claude-sonnet-5-5, openai/gpt-5")
      expect(body).to include("<dd class=\"mono\">anthropic/claude-haiku-4-5</dd>")
    end

    it "shows what it may use by name only: tools, servers, shell, credentials, policy, subagents, versions" do
      expect(body).to include("<td>destructive, approval, not idempotent</td>").and include('{"namespace":"payments"}')
      expect(body).to include("https://[redacted]@loki.internal/mcp").and include("fleet-mcp-k8s --ro")
      expect(body).not_to include("LOKI_TOKEN")
      expect(body).to include("^jq ").and include("^jq .*--rawfile").and include("<dd class=\"mono\">jq</dd>")
      expect(body).to include("loki.internal").and include("platform base image")
      expect(body).to include("<td class=\"mono\">k8s-admin</td><td>kubernetes</td>").and include("<td>required</td>")
      expect(body).to include("<td class=\"mono\">replica</td><td>database</td>")
      expect(body).not_to include("admin-secret-path")
      expect(body).not_to include("replica.internal")
      expect(body).to include("badge-appa-enforce\">enforce</span>").and include("loki__query → external")
      expect(body).to include("$20.0000/day, $300.0000/month").and include("<dd>alice, bob</dd>")
      expect(body).to include("1800s, then deny")
      expect(body).to include(%(href="/ui/agents/payments/summarizer">payments/summarizer</a>))
      expect(body).to include(%(href="/ui/agents/infra/janitor">infra/janitor</a>)).and include("33.3333%")
      expect(body).to include("0123456789ab").and include("<td>inactive</td>")
      expect(body.index("sha256:v2")).to be < body.index("sha256:v1")
    end
  end

  it "shows model names as written without a readable model config" do
    allow(Fleet::ModelConfig).to receive(:default).and_raise(Fleet::ModelConfig::Error, "missing")
    version("payments", "k8s-alert-triage", triage_plan(model: Factories.model_spec(primary: "default-smart")))
    get page, headers: as_alice
    expect(response.body).to include("<dd class=\"mono\">default-smart</dd>")
  end
end

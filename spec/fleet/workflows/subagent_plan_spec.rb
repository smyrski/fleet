# typed: false
# frozen_string_literal: true

require "fleet/workflows/subagent_plan"
require_relative "../../support/factories"

# Plans of a parent and a child that overlap in some of everything.
module SubagentPlanFixtures
  C = Fleet::Contracts

  module_function

  def builtin(name) = Factories.tool_schema(name: name, source: "builtin")
  def mcp(name, server, **) = Factories.tool_schema(name: name, server: server, **)

  def cred(name, engine: "kubernetes", role: "ro", path: nil)
    C::CredentialSpec.new(name: name, engine: engine, role: role, path: path)
  end

  def server(name, credentials: [])
    C::McpServerSpec.new(name: name, transport: "stdio", credentials: credentials)
  end

  def parent
    Factories.run_plan(
      tools: [mcp("loki__query", "loki", pinned_arguments: { "tenant" => "payments" }), mcp("k8s__get", "k8s"),
              mcp("k8s__restart", "k8s", requires_approval: true),
              Factories.tool_schema(name: "shell", source: "shell"),
              *%w[ask_human spawn_subagent await_subagents remember].map { |n| builtin(n) }],
      credentials: [cred("kube"), cred("loki", engine: "kv", role: nil, path: "secret/loki")],
      mcp_servers: [server("loki", credentials: ["loki"]), server("k8s", credentials: ["kube"])],
      cli_policy: C::CliPolicy.new(allow: ["^kubectl get ", "^ls "], require_approval: ["^kubectl delete "],
                                   deny: ["rm -rf"]),
      sandbox: Factories.sandbox_spec(egress: ["loki:443", "k8s:443"], cli: %w[kubectl jq]),
      budget: Factories.budget(max_usd_micros: 4_000_000, max_wallclock_seconds: 3600),
      approvals: C::ApprovalSpec.new(approvers: ["@oncall"], channel: "#oncall", timeout_seconds: 600),
      subagents: C::SubagentSpec.new(enabled: true, max_depth: 2, allowed: ["child"]),
      flow_policy: C::FlowPolicySpec.new(enforcement: "enforce"), output_channel: "#oncall"
    )
  end

  def child
    Factories.run_plan(
      agent: Factories.agent_ref(name: "child"),
      tools: [mcp("loki__query", "loki", pinned_arguments: { "tenant" => "other" }), mcp("k8s__restart", "k8s"),
              mcp("github__pr", "github"),
              Factories.tool_schema(name: "scripts__dig", source: "scripts", server: "scripts"),
              Factories.tool_schema(name: "shell", source: "shell"),
              *%w[ask_human finish spawn_subagent await_subagents recall].map { |n| builtin(n) }],
      credentials: [cred("kube-ro"), cred("loki", engine: "kv", role: nil, path: "secret/other"),
                    cred("gh", engine: "github", role: "gh")],
      mcp_servers: [server("loki", credentials: ["loki"]), server("k8s", credentials: ["kube-ro"]),
                    server("github", credentials: ["gh"]), server("scripts")],
      cli_policy: C::CliPolicy.new(allow: ["^kubectl get ", "^curl "], require_approval: ["^kubectl apply "],
                                   deny: ["sudo"]),
      sandbox: Factories.sandbox_spec(egress: ["k8s:443", "evil:443"], cli: %w[kubectl aws]),
      budget: Factories.budget(max_usd_micros: 3_000_000, max_wallclock_seconds: 7200, max_turns: 9),
      approvals: C::ApprovalSpec.new(approvers: ["@child-team"]),
      subagents: C::SubagentSpec.new(enabled: true, max_depth: 3, allowed: ["grandchild"]),
      flow_policy: C::FlowPolicySpec.new(enforcement: "observe", sanitizers: ["redact-secrets"]),
      output_channel: "#child"
    )
  end

  def merged(plan, changes) = C::RunPlan.from_hash(plan.to_h.merge(changes))

  def derive(parent_plan = parent, child_plan = child, usd: 1_000_000, wallclock: 600)
    Fleet::Workflows::SubagentPlan.derive(parent: parent_plan, child: child_plan, max_usd_micros: usd,
                                          max_wallclock_seconds: wallclock)
  end
end

RSpec.describe Fleet::Workflows::SubagentPlan do
  include SubagentPlanFixtures

  it "keeps only what both have and the parent's pins and approval needs" do
    plan = derive
    expect(plan.agent.name).to eq("child")
    expect(plan.tools.map(&:name)).to eq(%w[k8s__restart shell finish spawn_subagent await_subagents])
    expect(plan.tools.first.requires_approval).to be(true)
    expect(plan.credentials.map(&:name)).to eq(["kube-ro"])
    expect(plan.mcp_servers.map(&:name)).to eq(["k8s"])
  end

  it "takes the parent's pinned arguments over the child's" do
    loki = cred("loki", engine: "kv", role: nil, path: "secret/loki")
    plan = derive(parent, merged(child, "credentials" => [loki.to_h]))
    expect(plan.tools.find { |t| t.name == "loki__query" }.pinned_arguments).to eq({ "tenant" => "payments" })
    expect(plan.mcp_servers.map(&:name)).to eq(["loki"])
  end

  it "intersects the shell policy and the sandbox" do
    plan = derive
    expect(plan.cli_policy.to_h).to eq({ "allow" => ["^kubectl get "], "deny" => ["sudo", "rm -rf"],
                                         "require_approval" => ["^kubectl apply ", "^kubectl delete "] })
    expect(plan.sandbox.egress).to eq(["k8s:443"])
    expect(plan.sandbox.cli).to eq(["kubectl"])
  end

  it "keeps a tool service only when its read and write credentials both survive" do
    split = merged(child, "mcp_servers" => [{ "name" => "k8s", "transport" => "streamable", "service" => true,
                                              "credentials" => ["kube-ro"], "write_credentials" => ["gh"] }])
    expect(derive(parent, split).mcp_servers).to eq([])
    same = merged(split, "mcp_servers" => [{ "name" => "k8s", "transport" => "streamable", "service" => true,
                                             "credentials" => ["kube-ro"], "write_credentials" => ["kube-ro"] }])
    expect(derive(parent, same).mcp_servers.map(&:name)).to eq(["k8s"])
  end

  it "matches a kubernetes credential by its namespace too" do
    other = merged(child, "credentials" => [cred("kube-ro").to_h.merge("namespace" => "other")])
    expect(derive(parent, other).credentials).to eq([])
  end

  it "caps the budget, shares the parent's approvals, bounds depth, enforces, and is quiet" do
    plan = derive
    expect(plan.budget.to_h).to include("max_usd_micros" => 1_000_000, "max_wallclock_seconds" => 600,
                                        "max_turns" => 9)
    expect(plan.approvals.to_h).to include("approvers" => ["@oncall"], "channel" => "#oncall")
    unchanneled = merged(parent, "approvals" => { "approvers" => ["@oncall"] }, "output_channel" => "#out")
    expect(derive(unchanneled).approvals.channel).to eq("#out")
    expect(plan.subagents.to_h).to include("enabled" => true, "max_depth" => 2, "allowed" => ["grandchild"])
    expect(plan.flow_policy.to_h).to include("enforcement" => "enforce", "sanitizers" => ["redact-secrets"])
    expect(plan.output_channel).to be_nil
    expect(derive(usd: 9_000_000, wallclock: 99_999).budget.to_h)
      .to include("max_usd_micros" => 3_000_000, "max_wallclock_seconds" => 7200)
  end

  it "drops the subagent builtins when either side has subagents off, and keeps an observing child observing" do
    relaxed = merged(parent, "subagents" => { "enabled" => false }, "flow_policy" => { "enforcement" => "observe" })
    plan = derive(relaxed)
    expect(plan.tools.map(&:name)).to eq(%w[k8s__restart shell finish])
    expect(plan.subagents.enabled).to be(false)
    expect(plan.flow_policy.to_h).to eq(child.flow_policy.to_h)
  end

  # ADR-0012: a child's session starts untrusted, so an enforced child needs the runtime's
  # remedy tool to get a blocked write approved, whichever side brought it.
  it "keeps the runtime's remedy tool for an enforcing child, and drops it for an observing one" do
    remedy = Factories.tool_schema(name: "execute_remedy_plan", source: "appa")
    with_remedy = ->(plan) { merged(plan, "tools" => plan.tools.map(&:to_h) + [remedy.to_h]) }
    expect(derive(with_remedy.call(parent)).tools.map(&:name)).to include("execute_remedy_plan")
    enforcing = merged(with_remedy.call(child), "flow_policy" => { "enforcement" => "enforce" })
    observing = merged(parent, "flow_policy" => { "enforcement" => "observe" })
    expect(derive(observing, enforcing).tools.map(&:name)).to include("execute_remedy_plan")
    expect(derive(observing, with_remedy.call(child)).tools.map(&:name)).not_to include("execute_remedy_plan")
    expect(derive(with_remedy.call(parent), enforcing).tools.map(&:name).count("execute_remedy_plan")).to eq(1)
  end
end

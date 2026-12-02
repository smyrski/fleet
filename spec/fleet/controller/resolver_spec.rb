# typed: false
# frozen_string_literal: true

require "fleet/controller"
require "support/agent_fixture"

RSpec.describe Fleet::Controller::Resolver do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:catalog) { Fleet::Controller::Catalog.load(root) }
  let(:introspector) { AgentFixture::FakeIntrospector.new }

  after { FileUtils.rm_rf(root) }

  define_method(:manifest) do |yaml, name: "a"|
    Fleet::Schema::AgentManifest.load(AgentFixture.write_agent(File.join(root, "agents", name), yaml: yaml),
                                      repo_root: root)
  end

  define_method(:minimal_with) do |tools:, extra: { "credentials" => [AgentFixture::GITHUB_CREDENTIAL] }|
    yaml = Marshal.load(Marshal.dump(AgentFixture::MINIMAL_AGENT))
    yaml["spec"]["tools"] = tools
    yaml["spec"].merge!(extra)
    yaml
  end

  describe ".resolve with the full fixture" do
    subject(:plan) { described_class.resolve(manifest(AgentFixture::FULL_AGENT), catalog, introspector: introspector) }

    it "produces a RunPlan with every tool kind and the unbuilt hash placeholder" do
      expect(plan).to be_a(Fleet::Contracts::RunPlan)
      expect(plan.bundle_hash).to eq(described_class::UNBUILT_HASH)
      expect(plan.agent.to_s).to eq("payments/full")
      expect(plan.tools.map(&:name)).to eq(
        %w[loki__query loki__label_values notion__search notion__create_writeup shell scripts__one scripts__two
           ask_human post_message load_skill read_more remember recall spawn_subagent finish report_findings
           await_subagents
           execute_remedy_plan]
      )
      expect(plan.tools.map(&:source).uniq).to eq(%w[mcp shell scripts builtin appa])
      expect(plan.skills.map(&:name)).to eq(%w[one kubernetes-basics])
      expect(plan.cli_policy.allow).to eq(["^jq "])
      expect(plan.credentials.size).to eq(6)
      expect(plan.sandbox.cli).to eq(%w[jq grep])
      expect(plan.output_channel).to eq("#payments-oncall")
      expect(plan.flow_policy.enforcement).to eq("enforce")
      remedy = plan.tools.last
      expect(remedy.to_h).to include("risk" => "read", "idempotent" => false, "timeout_seconds" => 60)
      expect(remedy.input_schema["required"]).to eq(["offer_id"])
      expect(plan.system_prompt).to include("Available skills")
      expect(plan.to_h).to eq(Fleet::Contracts::RunPlan.from_hash(plan.to_h).to_h)
    end

    it "carries the quotas into the plan" do
      expect(plan.quotas.to_h).to eq("daily_usd_micros" => 200_000_000, "monthly_usd_micros" => 3_000_000_000)
      minimal = described_class.resolve(manifest(AgentFixture::MINIMAL_AGENT), catalog, introspector: introspector)
      expect(minimal.quotas.to_h).to eq({})
    end

    it "carries the description and owners for the catalog, falling back to agent.md's summary" do
      expect(plan.description).to eq("Everything on.")
      expect(plan.owners).to eq(["@payments-oncall"])
      minimal = described_class.resolve(manifest(AgentFixture::MINIMAL_AGENT), catalog, introspector: introspector)
      expect(minimal.description).to eq("Test agent.")
      expect(minimal.owners).to eq([])
    end

    it "pins scalar constraints, enums array constraints and carries catalog limits" do
      query = plan.tools.find { |t| t.name == "loki__query" }
      expect(query.pinned_arguments).to eq({ "tenant" => "payments" })
      expect(query.input_schema["properties"]).not_to have_key("tenant")
      expect(query.input_schema["required"]).to eq(["query"])
      expect(query.timeout_seconds).to eq(60)
      expect(query.max_output_bytes).to eq(1_048_576)
      expect(query.server).to eq("loki")
      expect(query.requires_approval).to be(false)
      label = plan.tools.find { |t| t.name == "loki__label_values" }
      expect(label.pinned_arguments).to eq({ "tenant" => "payments" }) # from the "*" constraint
      expect(label.requires_approval).to be(true) # listed under require_approval
      writeup = plan.tools.find { |t| t.name == "notion__create_writeup" }
      expect(writeup.input_schema["properties"]["template"]["enum"]).to eq(%w[incident postmortem])
      expect(writeup.input_schema["properties"]["template"]["type"]).to eq("string")
      expect(writeup.requires_approval).to be(true)
      expect(writeup.risk).to eq("write")
      expect(writeup.idempotent).to be(false)
      expect(catalog.fetch("loki").tools["query"].input_schema["properties"]).to have_key("tenant") # not mutated
    end

    it "builds platform tool service specs that lease their own credentials, and the streamable scripts server" do
      loki, notion, scripts = plan.mcp_servers
      expect(loki.transport).to eq("streamable")
      expect(loki.url).to end_with("/mcp/loki")
      expect([loki.service, notion.service, scripts.service]).to eq([true, true, false])
      expect(loki.env).to eq({}) # no placeholder: the service leases the credential, not the sandbox
      expect(loki.credentials).to eq(["loki-token"])
      expect(loki.write_credentials).to eq([])
      expect(notion.env).to eq({})
      expect(notion.credentials).to eq(["notion-token"]) # named, never the first kv credential
      expect(scripts.name).to eq("scripts")
      expect(scripts.transport).to eq("streamable")
      expect(scripts.url).to eq(Fleet::Controller::Config::SCRIPTS_MCP_URL)
      expect(scripts.command).to eq(["fleet-scripts-server", "/bundle"])
      expect(scripts.credentials).to eq(["github-app"])
    end

    it "builds the shell and script tools" do
      shell = plan.tools.find { |t| t.name == "shell" }
      expect(shell.description).to include("jq, grep", "no credentials")
      expect(shell.input_schema["required"]).to eq(["command"])
      expect(shell.risk).to eq("write")
      one, two = plan.tools.select { |t| t.source == "scripts" }
      expect(one.timeout_seconds).to eq(Fleet::Controller::Config::SCRIPT_TIMEOUT_SECONDS)
      expect(two.timeout_seconds).to eq(30)
      expect(two.server).to eq("scripts")
      expect(two.description).to eq("Fake two.")
      expect(introspector.calls.map { |p| File.basename(p) }).to eq(%w[one.py two.rb])
    end
  end

  describe "edge cases" do
    it "exposes every catalog tool when allow is absent and skips shell, scripts and spawn_subagent" do
      plan = described_class.resolve(manifest(minimal_with(tools: { "mcp" => [{ "ref" => "forge",
                                                                                "credentials" => ["gh"] }] })),
                                     catalog, introspector: introspector)
      expect(plan.tools.map(&:name)).to eq(
        %w[forge__get_pr forge__merge_pr forge__delete_branch forge__uncontracted ask_human post_message
           load_skill read_more remember recall report_findings finish]
      )
      expect(plan.mcp_servers.map(&:name)).to eq(["forge"])
      expect(plan.mcp_servers.first.transport).to eq("stdio")
      expect(plan.mcp_servers.first.credentials).to eq(["gh"])
      expect(plan.mcp_servers.first.env).to eq({ "GITHUB_API" => "https://api.github.com",
                                                 "GITHUB_TOKEN" => "{{ credential.gh }}" })
      expect(introspector.calls).to eq([])
    end

    it "applies risk defaults, forced approvals and exceptions" do
      tools = { "mcp" => [{ "ref" => "forge", "allow" => %w[get_pr merge_pr delete_branch],
                            "require_approval" => ["get_pr"], "policy_exceptions" => %w[merge_pr delete_branch],
                            "credentials" => ["gh"] }] }
      plan = described_class.resolve(manifest(minimal_with(tools: tools)), catalog, introspector: introspector)
      by_name = plan.tools.to_h { |t| [t.name, t.requires_approval] }
      expect(by_name["forge__get_pr"]).to be(true)       # forced
      expect(by_name["forge__merge_pr"]).to be(false)    # excepted (catalog default already false)
      expect(by_name["forge__delete_branch"]).to be(true) # destructive cannot be excepted
      notion = { "mcp" => [{ "ref" => "notion", "allow" => ["append_section"],
                             "policy_exceptions" => ["append_section"], "credentials" => ["nt"] }] }
      extra = { "credentials" => [{ "name" => "nt", "engine" => "kv", "path" => "secret/notion" }] }
      plan = described_class.resolve(manifest(minimal_with(tools: notion, extra: extra), name: "b"), catalog,
                                     introspector: introspector)
      expect(plan.tools.first.requires_approval).to be(false)
    end

    it "puts a list constraint on an array parameter as its items' enum" do
      tools = { "mcp" => [{ "ref" => "github", "allow" => %w[add_labels list_issues],
                            "constraints" => { "add_labels" => { "labels" => %w[triage incident] },
                                               "list_issues" => { "labels" => %w[bug] } },
                            "credentials" => ["gh"] }] }
      plan = described_class.resolve(manifest(minimal_with(tools: tools)), catalog, introspector: introspector)
      add, list = plan.tools.first(2)
      expect(add.input_schema["properties"]["labels"])
        .to eq({ "type" => "array", "items" => { "type" => "string", "enum" => %w[triage incident] },
                 "minItems" => 1, "maxItems" => 10 })
      expect(list.input_schema.dig("properties", "labels", "items", "enum")).to eq(%w[bug])
      catalog.fetch("github").tools["list_issues"].input_schema["properties"]["labels"].delete("items")
      bare = described_class.resolve(manifest(minimal_with(tools: tools)), catalog, introspector: introspector)
      expect(bare.tools[1].input_schema.dig("properties",
                                            "labels")).to eq({ "type" => "array", "items" => { "enum" => %w[bug] } })
    end

    it "creates enum properties for constrained parameters the schema does not list and drops emptied required" do
      tools = { "mcp" => [{ "ref" => "forge", "allow" => %w[get_pr merge_pr],
                            "constraints" => { "get_pr" => { "repo" => %w[org/a org/b] },
                                               "merge_pr" => { "number" => 7, "repo" => "org/a" } },
                            "credentials" => ["gh"] }] }
      plan = described_class.resolve(manifest(minimal_with(tools: tools)), catalog, introspector: introspector)
      get_pr, merge_pr = plan.tools.first(2)
      expect(get_pr.input_schema["properties"]["repo"]).to eq({ "type" => "string", "enum" => %w[org/a org/b] })
      expect(get_pr.pinned_arguments).to eq({})
      expect(merge_pr.pinned_arguments).to eq({ "number" => 7, "repo" => "org/a" })
      expect(merge_pr.input_schema).not_to have_key("required")
      expect(merge_pr.input_schema["properties"]).to eq({})
    end

    it "never fills notion's NOTION_TOKEN from loki-token, and raises instead of guessing a binding" do
      creds = { "credentials" => [{ "name" => "loki-token", "engine" => "kv", "path" => "secret/fleet/loki" },
                                  { "name" => "notion-token", "engine" => "kv", "path" => "secret/fleet/notion" }] }
      unbound = { "mcp" => [{ "ref" => "loki", "credentials" => ["loki-token"] }, { "ref" => "notion" }] }
      expect do
        described_class.resolve(manifest(minimal_with(tools: unbound, extra: creds)), catalog,
                                introspector: introspector)
      end.to raise_error(described_class::Error, /\Anotion: notion needs a kv credential for NOTION_TOKEN/)
      both = { "mcp" => [{ "ref" => "notion", "credentials" => %w[loki-token notion-token] }] }
      expect do
        described_class.resolve(manifest(minimal_with(tools: both, extra: creds), name: "b"), catalog,
                                introspector: introspector)
      end.to raise_error(described_class::Error, /name 2: loki-token, notion-token/)
      bound = { "mcp" => [{ "ref" => "loki", "credentials" => ["loki-token"] },
                          { "ref" => "notion", "credentials" => ["notion-token"] }] }
      loki, notion = described_class.resolve(manifest(minimal_with(tools: bound, extra: creds), name: "c"), catalog,
                                             introspector: introspector).mcp_servers
      expect([loki.credentials, notion.credentials]).to eq([["loki-token"], ["notion-token"]])
    end

    it "carries a tool service's separate read and write bindings into the plan" do
      creds = { "credentials" => [{ "name" => "notion-ro", "engine" => "kv", "path" => "secret/fleet/notion-ro" },
                                  { "name" => "notion-rw", "engine" => "kv", "path" => "secret/fleet/notion-rw",
                                    "require_approval" => true }],
                "approvals" => { "approvers" => ["@x"] } }
      split = { "mcp" => [{ "ref" => "notion",
                            "credentials" => { "read" => ["notion-ro"], "write" => ["notion-rw"] } }] }
      notion = described_class.resolve(manifest(minimal_with(tools: split, extra: creds)), catalog,
                                       introspector: introspector).mcp_servers.first
      expect([notion.credentials, notion.write_credentials, notion.service])
        .to eq([["notion-ro"], ["notion-rw"], true])
      expect(notion.credentials_for("read")).to eq(["notion-ro"])
      expect(notion.credentials_for("write")).to eq(["notion-rw"])
      expect(notion.all_credentials).to eq(%w[notion-ro notion-rw])
    end

    it "raises for unknown catalog entries and tools" do
      expect do
        described_class.resolve(manifest(minimal_with(tools: { "mcp" => [{ "ref" => "nope" }] })), catalog,
                                introspector: introspector)
      end.to raise_error(described_class::Error, /unknown catalog tool nope/)
      expect do
        described_class.resolve(manifest(minimal_with(tools: { "mcp" => [{ "ref" => "loki", "allow" => ["zap"] }] })),
                                catalog, introspector: introspector)
      end.to raise_error(described_class::Error, /loki has no tool zap/)
    end
  end
end

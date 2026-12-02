# typed: false
# frozen_string_literal: true

require "fleet/schema"
require "support/agent_fixture"

RSpec.describe Fleet::Schema::AgentManifest do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:dir) { AgentFixture.write_agent(File.join(root, "agents", "full")) }

  after { FileUtils.rm_rf(root) }

  describe ".load with the full fixture" do
    subject(:manifest) { described_class.load(dir, repo_root: root) }

    it "reads identity, instructions and front matter" do
      expect(manifest.agent.to_s).to eq("payments/full")
      expect(manifest.owners).to eq(["@payments-oncall"])
      expect(manifest.description).to eq("Everything on.")
      expect(manifest.instructions).to include("## Procedure")
      expect(manifest.instructions_meta["name"]).to eq("full")
      expect(manifest.raw["kind"]).to eq("Agent")
    end

    it "resolves local and shared skills" do
      one, shared = manifest.skills
      expect(one.name).to eq("one")
      expect(one.description).to eq("The first skill.")
      expect(one.path).to eq("skills/one.md")
      expect(one.shared).to be(false)
      expect(shared.name).to eq("kubernetes-basics")
      expect(shared.path).to eq("skills/shared/kubernetes-basics.md")
      expect(shared.source_path).to eq(File.join(root, "skills", "kubernetes-basics.md"))
      expect(shared.shared).to be(true)
    end

    it "builds the model, triggers and tools" do
      expect(manifest.model.fallbacks).to eq(["anthropic/claude-sonnet-5-5"])
      expect(manifest.model.params.temperature).to eq(0.2)
      expect(manifest.model.params.max_output_tokens).to eq(2048)
      expect(manifest.routing).to eq({ "cheap_turns_after" => 20, "cheap_model" => "default-fast" })
      expect(manifest.triggers.map(&:type)).to eq(%w[alertmanager slack schedule database api])
      expect(manifest.triggers[3].config["credential"]).to eq("payments-db-ro")
      expect(manifest.tools.mcp.first.constraints).to eq({ "query" => { "tenant" => "payments" },
                                                           "*" => { "tenant" => "payments" } })
      expect(manifest.tools.mcp.first.require_approval).to eq(["label_values"])
      expect(manifest.tools.cli.commands).to eq(%w[jq grep])
      expect(manifest.tools.cli.policy.deny).to eq(["^jq .*--rawfile"])
      expect(manifest.tools.scripts.last.timeout_seconds).to eq(30)
      expect(manifest.tools.scripts.last.credentials).to eq(["github-app"])
      expect(manifest.tools.scripts.first.timeout_seconds).to be_nil
      expect(manifest.builtins).to include("spawn_subagent")
    end

    it "builds credentials, sandbox, budget and the policy sections" do
      gh = manifest.credentials.find { |c| c.name == "github-app" }
      expect(gh.require_approval).to be(false)
      expect(gh.inject).to eq({ "GITHUB_TOKEN" => "token" })
      expect(manifest.credentials.find { |c| c.name == "k8s-rollback" }.require_approval).to be(true)
      expect(manifest.credentials.first.ttl_seconds).to eq(1800)
      expect(manifest.sandbox.cli).to eq(%w[jq grep])
      expect(manifest.credentials.first.namespace).to eq("payments")
      expect(manifest.sandbox.scratch_bytes).to eq(1024**3)
      expect(manifest.sandbox.isolation).to eq("standard")
      expect(manifest.budget.max_wallclock_seconds).to eq(7200)
      expect(manifest.budget.on_exhausted).to eq("stop")
      expect(manifest.quotas.to_h).to eq({ "daily_usd_micros" => 200_000_000, "monthly_usd_micros" => 3_000_000_000 })
      expect(manifest.subagents.enabled).to be(true)
      expect(manifest.subagents.budget_share_ppm).to eq(1_000_000)
      expect(manifest.approvals.timeout_seconds).to eq(1800)
      expect(manifest.policy.flow.enforcement).to eq("enforce")
      expect(manifest.policy.audience).to eq({ "internal" => ["@slack:channel/#payments-oncall"] })
      expect(manifest.policy.subagent_returns).to eq(["check"])
      expect(manifest.output.slack_channel).to eq("#payments-oncall")
      expect(manifest.output.thread_per_run).to be(false)
      expect(manifest.output.retain_transcript_seconds).to eq(90 * 86_400)
      expect(manifest.memory.scope).to eq("team")
    end
  end

  describe ".load with the minimal fixture" do
    subject(:manifest) do
      described_class.load(AgentFixture.write_agent(File.join(root, "agents", "minimal"),
                                                    yaml: AgentFixture::MINIMAL_AGENT, instructions: "Do things.\n"))
    end

    it "applies defaults everywhere" do
      expect(manifest.owners).to eq([])
      expect(manifest.description).to eq("")
      expect(manifest.instructions_meta).to eq({})
      expect(manifest.skills).to eq([])
      expect(manifest.model.params.temperature).to be_nil
      expect(manifest.model.params.max_output_tokens).to eq(4096)
      expect(manifest.routing).to eq({})
      expect(manifest.triggers).to eq([])
      expect(manifest.tools.mcp).to eq([])
      expect(manifest.tools.cli.commands).to eq([])
      expect(manifest.tools.scripts).to eq([])
      expect(manifest.tools.builtins).to be_nil
      expect(manifest.builtins).to eq(Fleet::Schema::AgentSchema::BUILTINS)
      expect(manifest.credentials).to eq([])
      expect(manifest.sandbox.scratch_bytes).to eq(512 * 1024 * 1024)
      expect(manifest.budget.on_exhausted).to eq("summarize_and_stop")
      expect(manifest.quotas.to_h).to eq({})
      expect(manifest.subagents.enabled).to be(false)
      expect(manifest.subagents.budget_share_ppm).to eq(500_000)
      expect(manifest.approvals.approvers).to eq([])
      expect(manifest.policy.flow.enforcement).to eq("observe")
      expect(manifest.output.slack_channel).to be_nil
      expect(manifest.output.thread_per_run).to be(true)
      expect(manifest.output.retain_transcript_seconds).to be_nil
      expect(manifest.memory.scope).to eq("none")
    end
  end

  describe "partial sections" do
    it "fills mcp, script and credential defaults when only required keys are given" do
      yaml = Marshal.load(Marshal.dump(AgentFixture::MINIMAL_AGENT))
      yaml["spec"]["tools"] = { "mcp" => [{ "ref" => "loki" }], "scripts" => [{ "path" => "scripts/a.py" }],
                                "cli" => { "commands" => ["jq"] } }
      yaml["spec"]["credentials"] = [{ "name" => "t", "engine" => "kv" }]
      yaml["spec"]["model"]["params"] = {}
      yaml["spec"]["sandbox"] = { "egress" => {} }
      yaml["spec"]["output"] = { "slack" => { "channel" => "#x" } }
      m = described_class.load(AgentFixture.write_agent(File.join(root, "agents", "p"), yaml: yaml))
      expect(m.tools.mcp.first.allow).to be_nil
      expect(m.tools.mcp.first.constraints).to eq({})
      expect(m.tools.mcp.first.policy_exceptions).to eq([])
      expect(m.tools.scripts.first.credentials).to eq([])
      expect(m.tools.cli.policy.allow).to eq([])
      expect(m.credentials.first.role).to be_nil
      expect(m.credentials.first.require_approval).to be(false)
      expect(m.sandbox.egress).to eq([])
      expect(m.output.thread_per_run).to be(true)
    end

    it "parses budget and quota dollars exactly into integer micro-USD" do
      yaml = Marshal.load(Marshal.dump(AgentFixture::MINIMAL_AGENT))
      yaml["spec"]["budget"]["max_usd"] = 1.005 # 1.005 * 1e6 is 1_004_999.9999999999 as a Float
      yaml["spec"]["quotas"] = { "daily_usd" => 0.000001, "monthly_usd" => 4096 }
      m = described_class.load(AgentFixture.write_agent(File.join(root, "agents", "money"), yaml: yaml))
      expect(m.budget.max_usd_micros).to be_an(Integer).and eq(1_005_000)
      expect(m.quotas.to_h).to eq("daily_usd_micros" => 1, "monthly_usd_micros" => 4_096_000_000)
    end

    it "refuses a dollar amount finer than a micro-USD" do
      yaml = Marshal.load(Marshal.dump(AgentFixture::MINIMAL_AGENT))
      yaml["spec"]["budget"]["max_usd"] = 0.0100001
      bad = AgentFixture.write_agent(File.join(root, "agents", "fine"), yaml: yaml)
      expect { described_class.load(bad) }.to raise_error(Fleet::Schema::LoadError) do |e|
        expect(e.errors.map(&:to_s)).to eq(["#/spec/budget/max_usd: 0.0100001 has more than 6 decimal places " \
                                            "(the smallest unit is 0.000001 USD)"])
      end
    end

    it "resolves a shared skill against the agent dir when no repo root is given" do
      m = described_class.load(dir)
      expect(m.skills.last.source_path).to eq(File.join(dir, "skills", "kubernetes-basics.md"))
      expect(m.skills.last.name).to eq("kubernetes-basics")
      expect(m.skills.last.description).to eq("")
    end

    it "falls back to the file name when a skill has no name in front matter" do
      File.write(File.join(dir, "skills", "one.md"), "No front matter\n")
      expect(described_class.load(dir, repo_root: root).skills.first.name).to eq("one")
    end

    it "tolerates a missing instructions file" do
      File.delete(File.join(dir, "agent.md"))
      m = described_class.load(dir, repo_root: root)
      expect(m.instructions).to eq("")
      expect(m.instructions_meta).to eq({})
    end
  end

  describe "load failures" do
    it "raises with schema errors for an invalid document" do
      yaml = Marshal.load(Marshal.dump(AgentFixture::MINIMAL_AGENT))
      yaml["spec"].delete("model")
      bad = AgentFixture.write_agent(File.join(root, "agents", "bad"), yaml: yaml)
      expect { described_class.load(bad) }.to raise_error(Fleet::Schema::LoadError) do |e|
        expect(e.errors.map(&:path)).to eq(["#/spec"])
      end
    end

    it "raises for missing, unparsable and non-mapping agent.yaml" do
      expect do
        described_class.load(File.join(root, "nope"))
      end.to raise_error(Fleet::Schema::LoadError, /does not exist/)
      File.write(File.join(dir, "agent.yaml"), "a: [unclosed\n")
      expect { described_class.load(dir) }.to raise_error(Fleet::Schema::LoadError, /not valid YAML/)
      File.write(File.join(dir, "agent.yaml"), "- a\n")
      expect { described_class.load(dir) }.to raise_error(Fleet::Schema::LoadError, /not a YAML mapping/)
    end
  end
end

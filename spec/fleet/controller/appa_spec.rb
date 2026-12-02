# typed: false
# frozen_string_literal: true

require "toml-rb"
require "fleet/controller"
require "fleet/gateway/config"
require "support/agent_fixture"

RSpec.describe Fleet::Controller::Appa do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:catalog) { Fleet::Controller::Catalog.load(root) }
  let(:introspector) { AgentFixture::FakeIntrospector.new }
  let(:platform) { described_class::Platform.load }
  # Keys and shapes accepted by OpenAPPA v0.38.1 (appa-policy/src/raw.rs, all deny_unknown_fields).
  let(:policy_keys) { %w[version trust_chain boundary tool authority sanitizer annotator audience limits deployment] }
  let(:tool_keys) { %w[name server description tags delta forwards requires effects parameters annotator] }

  after { FileUtils.rm_rf(root) }

  define_method(:load_agent) do |yaml|
    manifest = Fleet::Schema::AgentManifest.load(AgentFixture.write_agent(File.join(root, "agents", "a"), yaml: yaml),
                                                 repo_root: root)
    [Fleet::Controller::Resolver.resolve(manifest, catalog, introspector: introspector), manifest]
  end

  define_method(:generate) do |yaml, plat = platform|
    plan, manifest = load_agent(yaml)
    TomlRB.parse(described_class.generate(plan, manifest, catalog, platform: plat))
  end

  define_method(:with_spec) do |base = AgentFixture::MINIMAL_AGENT, &block|
    yaml = Marshal.load(Marshal.dump(base))
    block.call(yaml["spec"])
    yaml
  end

  it "emits a self-contained v2 policy with the platform trust chain, remedies and bindings" do
    doc = generate(AgentFixture::FULL_AGENT)
    expect(doc.keys).to match_array(%w[policy externals])
    policy = doc["policy"]
    expect(policy.keys - policy_keys).to eq([])
    expect(policy).to include("version" => 2, "trust_chain" => %w[suspicious trusted])
    expect(policy["deployment"]["confined_results"]).to eq(policy["tool"].map { |t| t["name"] })
    expect(policy["sanitizer"].map { |s| s["name"] }).to eq(["redact-secrets"])
    expect(policy["sanitizer"].first["permits"]).to eq({ "trust" => { "from" => "suspicious", "to" => "trusted" } })
    expect(policy["authority"].first).to include("name" => "fleet-approval")
    expect(policy["authority"].first["permits"])
      .to eq({ "trust_below" => "trusted", "audience_missing" => ["public"], "attention" => ["*"] })
    expect(doc["externals"]).to eq(
      "timeout_ms" => 30_000, "max_body_bytes" => 65_536,
      "sanitizers" => { "redact-secrets" => { "builtin" => "redact-secrets" } },
      # The sandbox worker's relay on the run's loopback; the runtime holds no token.
      "authorities" => { "fleet-approval" => { "url" => "http://127.0.0.1:18788/appa/authority" } }
    )
    expect(doc["externals"]["authorities"]["fleet-approval"]["url"]).to eq(Fleet::AppaIdentity::RELAY_URL)
  end

  it "gives every tool its canonical name and an explicit contract from the catalog or the platform" do
    tools = generate(AgentFixture::FULL_AGENT)["policy"]["tool"].to_h { |t| [t["name"], t] }
    expect(tools.values.flat_map(&:keys).uniq - tool_keys).to eq([])
    expect(tools["mcp/loki/query"]).to eq({ "name" => "mcp/loki/query",
                                            "delta" => { "audience" => ["internal"], "trust" => "suspicious" },
                                            "requires" => {}, "effects" => [] })
    expect(tools["mcp/notion/create_writeup"]["effects"]).to eq(%w[mutate egress])
    expect(tools["host/kagent/shell"])
      .to include("delta" => { "trust" => "suspicious" }, "effects" => %w[mutate egress])
    expect(tools["mcp/scripts/one"]).to include("delta" => {}, "effects" => [])
    expect(tools["host/kagent/recall"]["delta"]).to eq({ "trust" => "suspicious" })
    expect(tools["host/kagent/finish"]["requires"]).to eq({ "audience" => { "contains" => ["internal"] } })
    expect(tools.values).to all(include("delta", "requires", "effects"))
  end

  it "never names the runtime's own remedy tool, which an enforcing agent's plan carries" do
    names = generate(AgentFixture::FULL_AGENT)["policy"]["tool"].map { |t| t["name"] }
    expect(names.grep(/execute_remedy_plan/)).to eq([])
  end

  it "keeps the runtime's external timeout inside the remedy budget and above the relay's" do
    timeout_ms = platform.externals.fetch("timeout_ms")
    expect(timeout_ms).to be < Fleet::AppaIdentity::REMEDY_TIMEOUT_SECONDS * 1000
    expect(timeout_ms).to be > Fleet::AppaIdentity::RELAY_TIMEOUT_SECONDS * 1000
  end

  it "leaves out remedies an agent does not name" do
    doc = generate(AgentFixture::MINIMAL_AGENT)
    expect(doc["policy"].keys).not_to include("sanitizer", "authority")
    expect(doc["externals"]).to eq("timeout_ms" => 30_000, "max_body_bytes" => 65_536)
  end

  it "has a platform contract for every built-in, shell and scripts" do
    expect(platform.contracts.keys).to match_array(Fleet::Controller::Builtins::NAMES + %w[shell scripts])
    platform.contracts.each_value do |contract|
      expect(contract.keys).to include(*described_class::CONTRACT_KEYS)
    end
  end

  it "keeps every built-in catalog contract complete" do
    Fleet::Controller::Catalog.load.entries.each_value do |entry|
      expect(entry.contracts.keys).to match_array(entry.tools.keys)
      entry.tools.each do |name, tool|
        expect(described_class.contract_problems(entry.contracts.fetch(name), tool.risk)).to eq([])
      end
    end
  end

  it "carries catalog contract forwards and defaults missing keys" do
    yaml = with_spec do |s|
      s["tools"] = { "mcp" => [{ "ref" => "forge", "allow" => %w[get_pr merge_pr], "credentials" => ["gh"] }] }
      s["credentials"] = [AgentFixture::GITHUB_CREDENTIAL]
    end
    tools = generate(yaml)["policy"]["tool"].to_h { |t| [t["name"], t] }
    expect(tools["mcp/forge/get_pr"]["delta"]).to eq({ "audience" => ["internal"] })
    expect(tools["mcp/forge/get_pr"]["forwards"]).to eq({ "audience" => ["internal"] })
    expect(tools["mcp/forge/get_pr"]).not_to include("arguments")
    expect(tools["mcp/forge/get_pr"]["effects"]).to eq([])
    expect(tools["mcp/forge/merge_pr"]).to include("delta" => {}, "effects" => ["mutate"],
                                                   "requires" => { "effects" => { "excludes" => ["egress"] } })
  end

  it "defaults effects by risk when a catalog contract omits them" do
    yaml = with_spec do |s|
      s["tools"] = { "mcp" => [{ "ref" => "forge", "allow" => %w[delete_branch], "credentials" => ["gh"] }] }
      s["credentials"] = [AgentFixture::GITHUB_CREDENTIAL]
    end
    catalog.find("forge").contracts["delete_branch"] = {}
    expect(generate(yaml)["policy"]["tool"].first["effects"]).to eq(["mutate"])
  end

  it "refuses a tool without a contract" do
    yaml = with_spec do |s|
      s["tools"] = { "mcp" => [{ "ref" => "forge", "allow" => %w[uncontracted], "credentials" => ["gh"] }] }
      s["credentials"] = [AgentFixture::GITHUB_CREDENTIAL]
    end
    expect { generate(yaml) }.to raise_error(described_class::Error, /forge__uncontracted has no OpenAPPA contract/)
    ghost = Fleet::Contracts::ToolSchema.new(name: "ghost__x", description: "", input_schema: {}, server: "ghost")
    expect { described_class.contract_for(ghost, catalog, platform) }.to raise_error(described_class::Error)
  end

  it "refuses remedies the platform does not define or bind" do
    yaml = with_spec { |s| s["policy"] = { "sanitizers" => ["nope"] } }
    expect { generate(yaml) }.to raise_error(described_class::Error, "sanitizer nope is not defined in policies/appa")
    unbound = described_class::Platform.new(policy: platform.policy, externals: { "timeout_ms" => 1 },
                                            contracts: platform.contracts)
    yaml = with_spec { |s| s["policy"] = { "authorities" => ["fleet-approval"] } }
    expect { generate(yaml, unbound) }
      .to raise_error(described_class::Error, "authority fleet-approval has no [externals] binding")
    bare = described_class::Platform.new(policy: {}, externals: {}, contracts: platform.contracts)
    bare_doc = generate(AgentFixture::MINIMAL_AGENT, bare)
    expect(bare_doc["policy"]).not_to include("trust_chain")
    expect(bare_doc["policy"]["deployment"].keys).to eq(["confined_results"])
    expect(bare_doc.fetch("externals", {})).to eq({})
  end

  it "reports an unreadable platform policy directory" do
    expect { described_class::Platform.load(root) }.to raise_error(described_class::Error, /unreadable/)
  end

  it "lists contract problems" do
    expect(described_class.contract_problems({ "effects" => [] }, "write"))
      .to eq(["missing delta", "missing requires", "write tool must record a mutate or egress effect"])
    expect(described_class.contract_problems({}, "read"))
      .to eq(["missing delta", "missing requires", "missing effects"])
    expect(described_class.contract_problems({ "delta" => {}, "requires" => {}, "effects" => [],
                                               "arguments" => {} }, "read"))
      .to eq(["unknown key arguments"])
  end

  describe ".taint" do
    let(:yaml) do
      with_spec do |s|
        s["tools"] = { "mcp" => [{ "ref" => "forge", "allow" => %w[get_pr merge_pr], "credentials" => ["gh"] }],
                       "cli" => { "commands" => ["jq"], "policy" => { "allow" => ["^jq "] } },
                       "builtins" => %w[recall finish] }
        s["credentials"] = [AgentFixture::GITHUB_CREDENTIAL]
      end
    end

    it "resolves the trust half of the same contracts into the plan: what lowers trust and what needs it" do
      catalog.find("forge").contracts["get_pr"] = { "delta" => { "trust" => "suspicious" }, "requires" => {},
                                                    "effects" => [] }
      catalog.find("forge").contracts["merge_pr"] = { "delta" => {}, "requires" => { "trust" => "trusted" },
                                                      "effects" => ["mutate"] }
      plan, = load_agent(yaml)
      expect(plan.taint.to_h).to eq("trust_chain" => %w[suspicious trusted],
                                    "lowers" => { "forge__get_pr" => "suspicious", "shell" => "suspicious",
                                                  "recall" => "suspicious" },
                                    "requires" => { "forge__merge_pr" => "trusted" }, "start" => "suspicious")
      expect(described_class.taint(plan.tools, catalog, platform: platform).to_h).to eq(plan.taint.to_h)
    end

    # ADR-0012: the platform's starting label is the chain's bottom, and the plan carries it.
    it "starts every run at the trust of the platform's starting label, which must be a rank of the chain" do
      expect(platform.policy.dig("deployment", "starting_label")).to eq("trust" => "suspicious")
      expect(platform.policy["trust_chain"].first).to eq("suspicious")
      plan, = load_agent(yaml)
      expect(plan.taint.start).to eq("suspicious")
      unlabeled = described_class::Platform.new(policy: { "trust_chain" => %w[suspicious trusted] }, externals: {},
                                                contracts: platform.contracts)
      expect(described_class.taint(plan.tools, catalog, platform: unlabeled).start).to be_nil
      bogus = described_class::Platform.new(
        policy: { "trust_chain" => %w[suspicious trusted], "deployment" => { "starting_label" => { "trust" => "x" } } },
        externals: {}, contracts: platform.contracts
      )
      expect { described_class.taint(plan.tools, catalog, platform: bogus) }
        .to raise_error(described_class::Error, "starting_label trust x is not in the trust chain")
    end

    it "skips a tool with no contract, and refuses a built-in that needs trust (the workflow cannot gate one)" do
      catalog.find("forge").contracts.delete("get_pr")
      plan, = load_agent(yaml)
      expect(plan.taint.lowers).not_to have_key("forge__get_pr")
      strict = described_class::Platform.new(
        policy: {}, externals: {},
        contracts: platform.contracts.merge("recall" => { "requires" => { "trust" => "trusted" } })
      )
      expect { described_class.taint(plan.tools, catalog, platform: strict) }
        .to raise_error(described_class::Error, "built-in recall cannot require trust")
      expect(described_class.taint([], catalog, platform: strict).trust_chain).to eq([])
    end
  end
end

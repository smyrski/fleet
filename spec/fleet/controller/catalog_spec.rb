# typed: false
# frozen_string_literal: true

require "fleet/controller"
require "support/agent_fixture"

RSpec.describe Fleet::Controller::Catalog do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }

  after { FileUtils.rm_rf(root) }

  describe ".load" do
    it "loads the built-in loki and notion entries as streamable platform servers" do
      catalog = described_class.load
      expect(catalog.names).to include("github", "kubernetes", "loki", "notion", "pagerduty", "prometheus")
      loki = catalog.fetch("loki")
      expect(loki.builtin).to be(true)
      expect(loki.transport).to eq("streamable")
      expect(loki.url).to eq("#{Fleet::Controller::Config::PLATFORM_MCP_BASE_URL}/loki")
      expect(loki.command).to eq(["fleet-mcp-loki"])
      expect(loki.credentials.map(&:inject)).to eq(["LOKI_TOKEN"])
      expect(loki.tools.keys).to eq(%w[query label_values labels series])
      expect(loki.tools["query"].timeout_seconds).to eq(60)
      expect(loki.tools["query"].max_output_bytes).to eq(1_048_576)
      expect(loki.tools["query"].input_schema["required"]).to eq(["query"])
      expect(loki.constraints_schema).to eq({ "tenant" => { "type" => "string" } })
      expect(loki.contracts.keys).to eq(%w[query label_values labels series])
      notion = catalog.fetch("notion")
      expect(notion.tools.keys).to eq(%w[search get_page create_writeup append_section])
      expect(notion.tools["create_writeup"].risk).to eq("write")
      expect(notion.tools["create_writeup"].default_requires_approval).to be(true)
      expect(notion.credentials.map(&:inject)).to eq(["NOTION_TOKEN"])
      expect([loki.service, notion.service]).to eq([true, true])
    end

    it "loads the built-in aws entry: one aws credential, reads that lower trust, writes that mutate" do
      aws = described_class.load.fetch("aws")
      expect([aws.service, aws.credentials.map { |c| [c.engine, c.inject] }]).to eq([true, [%w[aws AWS]]])
      expect(aws.tools.transform_values(&:risk))
        .to eq("cloudwatch_metrics" => "read", "cloudwatch_alarms" => "read", "describe" => "read",
               "cloudtrail_events" => "read", "health_events" => "read", "set_desired_capacity" => "write",
               "call" => "write")
      expect(aws.constraints_schema.keys).to eq(%w[region account resources allow])
      expect(aws.contracts.slice("set_desired_capacity", "call").values.map { |c| c["effects"] })
        .to eq([["mutate"], ["mutate"]])
      expect(aws.contracts.values.filter_map { |c| c.dig("delta", "trust") }.uniq).to eq(["suspicious"])
    end

    it "loads the built-in prometheus entry: read-only tools, an optional kv credential, untrusted output" do
      prometheus = described_class.load.fetch("prometheus")
      expect([prometheus.service, prometheus.command]).to eq([true, ["fleet-mcp-prometheus"]])
      expect(prometheus.tools.keys).to eq(%w[query query_range alerts rules targets series])
      expect(prometheus.tools.values.map(&:risk).uniq).to eq(["read"])
      expect(prometheus.credentials.map do |c|
        [c.engine, c.inject, c.optional]
      end).to eq([["kv", "PROMETHEUS_TOKEN", true]])
      expect(prometheus.constraints_schema.keys).to eq(%w[tenant matcher])
      expect(prometheus.contracts.transform_values { |c| c.dig("delta", "trust") }.values.uniq).to eq(["suspicious"])
      expect(prometheus.tools["rules"].max_output_bytes).to eq(65_536)
    end

    it "treats a built-in pointed at a url of its own as an ordinary server, not a platform tool service" do
      dir = AgentFixture.tmpdir
      doc = YAML.safe_load_file(File.join(described_class::BUILTIN_DIR, "notion.yaml"))
      doc["spec"]["url"] = "http://notion.example.test/mcp"
      File.write(File.join(dir, "notion.yaml"), YAML.dump(doc))
      notion = described_class.load(builtin_dir: dir).fetch("notion")
      expect([notion.builtin, notion.service, notion.url]).to eq([true, false, "http://notion.example.test/mcp"])
    ensure
      FileUtils.rm_rf(dir)
    end

    it "adds tools/<name>/tool.yaml entries from an agents repo" do
      catalog = described_class.load(root)
      gh = catalog.fetch("forge")
      expect(gh.builtin).to be(false)
      expect(gh.transport).to eq("stdio")
      expect(gh.url).to be_nil
      expect(gh.env).to eq({ "GITHUB_API" => "https://api.github.com" })
      expect(gh.source_path).to end_with("tools/forge/tool.yaml")
      merge = gh.tools["merge_pr"]
      expect(merge.idempotent).to be(false)
      expect(merge.default_requires_approval).to be(false)
      expect(merge.timeout_seconds).to eq(30)
      expect(merge.max_output_bytes).to eq(65_536)
      expect(merge.description).to eq("Merge a PR")
      get = gh.tools["get_pr"]
      expect(get.idempotent).to be(true)
      expect(get.default_requires_approval).to be(false)
      expect(get.description).to eq("Call the get_pr tool.")
      expect(get.input_schema).to eq({ "type" => "object", "properties" => {} })
      expect(gh.tools["delete_branch"].default_requires_approval).to be(true)
    end

    it "defaults an entry with only the required keys" do
      minimal = { "apiVersion" => "fleet/v1", "kind" => "Tool", "metadata" => { "name" => "mini" },
                  "spec" => { "tools" => { "ping" => { "risk" => "read" } } } }
      AgentFixture.write_repo_root(root, tool_yaml: minimal, tool_name: "mini")
      mini = described_class.load(root).fetch("mini")
      expect(mini.owners).to eq([])
      expect(mini.description).to eq("")
      expect(mini.command).to eq([])
      expect(mini.url).to end_with("/mcp/mini")
      expect(mini.credentials).to eq([])
      expect(mini.contracts).to eq({})
    end

    it "keeps an explicit url" do
      remote = AgentFixture::TEAM_TOOL.merge("spec" => AgentFixture::TEAM_TOOL["spec"].merge(
        "transport" => "streamable", "url" => "https://mcp.example.com/forge"
      ))
      AgentFixture.write_repo_root(root, tool_yaml: remote)
      expect(described_class.load(root).fetch("forge").url).to eq("https://mcp.example.com/forge")
    end

    it "rejects entries that shadow a built-in, fail the schema, are not YAML or are misplaced" do
      AgentFixture.write_repo_root(root, tool_yaml: AgentFixture::TEAM_TOOL.merge("metadata" => { "name" => "loki" }),
                                         tool_name: "loki")
      expect { described_class.load(root) }.to raise_error(described_class::Error, /shadows a platform built-in/)
      FileUtils.rm_rf(File.join(root, "tools", "loki"))

      AgentFixture.write_repo_root(root, tool_yaml: { "kind" => "Tool" }, tool_name: "bad")
      expect { described_class.load(root) }.to raise_error(described_class::Error, /not a valid tool entry/)
      FileUtils.rm_rf(File.join(root, "tools", "bad"))

      AgentFixture.write_repo_root(root, tool_yaml: "a: [unclosed\n", tool_name: "broken")
      expect { described_class.load(root) }.to raise_error(described_class::Error, /not valid YAML/)
      FileUtils.rm_rf(File.join(root, "tools", "broken"))

      AgentFixture.write_repo_root(root, tool_yaml: AgentFixture::TEAM_TOOL, tool_name: "elsewhere")
      expect { described_class.load(root) }.to raise_error(described_class::Error, /must match directory/)
    end
  end

  describe ".detect_root" do
    it "finds a parent with a tools directory and returns nil otherwise" do
      agent_dir = File.join(root, "agents", "x")
      FileUtils.mkdir_p(agent_dir)
      expect(described_class.detect_root(agent_dir)).to eq(root)
      expect(described_class.detect_root(File.join(root, "a", "b", "c", "d"))).to be_nil
    end
  end

  describe "#find and #fetch" do
    it "returns nil or raises for unknown names" do
      catalog = described_class.load
      expect(catalog.find("nope")).to be_nil
      expect(catalog.find("loki")).to be_a(Fleet::Controller::CatalogEntry)
      expect { catalog.fetch("nope") }.to raise_error(described_class::Error, /unknown catalog tool nope/)
    end
  end
end

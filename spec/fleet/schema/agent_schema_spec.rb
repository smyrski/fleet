# typed: false
# frozen_string_literal: true

require "fleet/schema"
require "support/agent_fixture"

RSpec.describe Fleet::Schema::Validation do
  it "returns path-qualified errors without the schema uuid" do
    schema = { "type" => "object", "properties" => { "a" => { "type" => "integer" } } }
    errors = described_class.errors(schema, { "a" => "x" })
    expect(errors.map(&:to_s))
      .to eq(["#/a: The property '#/a' of type string did not match the following type: integer"])
  end
end

RSpec.describe Fleet::Schema::AgentSchema do
  let(:full) { Marshal.load(Marshal.dump(AgentFixture::FULL_AGENT)) }

  it "accepts the full and minimal fixtures and the example agent" do
    expect(described_class.validate(full)).to eq([])
    expect(described_class.validate(AgentFixture::MINIMAL_AGENT)).to eq([])
    example = YAML.safe_load_file(File.join(AgentFixture::EXAMPLE_DIR, "agent.yaml"))
    expect(described_class.validate(example)).to eq([])
  end

  it "accepts a canary block and rejects out-of-range or unknown canary options" do
    full["metadata"]["canary"] = { "percent" => 25, "duration" => "2h", "min_runs" => 5, "require_eval" => true,
                                   "max_failure_rate_increase_pct" => 5, "max_cost_increase_pct" => 50,
                                   "max_denial_rate_increase_pct" => 10, "auto" => false }
    expect(described_class.validate(full)).to eq([])
    full["metadata"]["canary"] = { "percent" => 100, "duration" => "soon", "colour" => "blue" }
    paths = described_class.validate(full).map(&:path)
    expect(paths).to include("#/metadata/canary/percent", "#/metadata/canary/duration", "#/metadata/canary")
  end

  it "reports missing required fields, bad enums and unknown keys with paths" do
    full["spec"].delete("budget")
    full["spec"]["model"]["primary"] = 5
    full["spec"]["bogus"] = 1
    full["spec"]["tools"]["builtins"] = ["nope"]
    paths = described_class.validate(full).map(&:path)
    expect(paths).to include("#/spec", "#/spec/model/primary", "#/spec/tools/builtins/0")
    expect(described_class.validate(full).map(&:message).join).to include("bogus")
  end

  it "requires per-trigger fields in Ruby so the message names them" do
    full["spec"]["triggers"] = [{ "type" => "database" }, { "type" => "schedule" }, { "type" => "api" }, "junk"]
    errors = described_class.validate(full)
    expect(errors.map(&:to_s)).to include(
      "#/spec/triggers/0: database trigger requires credential, target, query, cursor, interval",
      "#/spec/triggers/1: schedule trigger requires cron"
    )
  end

  it "tolerates non-object documents and missing trigger lists" do
    expect(described_class.validate("nope").size).to eq(1)
    expect(described_class.validate(AgentFixture::MINIMAL_AGENT.merge("spec" => "x")).size).to be >= 1
  end

  it "accepts dollar amounts to the micro and rejects finer ones" do
    full["spec"]["budget"]["max_usd"] = 1.000001
    full["spec"]["quotas"] = { "daily_usd" => 25, "monthly_usd" => 0.5 }
    expect(described_class.validate(full)).to eq([])
    full["spec"]["budget"]["max_usd"] = 1.0000001
    full["spec"]["quotas"] = { "daily_usd" => 0.1234567, "monthly_usd" => "lots" }
    errors = described_class.validate(full).map(&:to_s)
    expect(errors).to include(a_string_matching(%r{\A#/spec/budget/max_usd: 1.0000001 has more than 6 decimal}))
    expect(errors).to include(a_string_matching(%r{\A#/spec/quotas/daily_usd: 0.1234567 has more than 6 decimal}))
    expect(errors.grep(%r{quotas/monthly_usd})).to all(satisfy { |e| !e.include?("decimal places") }) # a type error
    full["spec"]["budget"]["max_usd"] = 2
    full["spec"]["quotas"] = { "daily_usd" => -1 }
    expect(described_class.validate(full).map(&:path)).to eq(["#/spec/quotas/daily_usd"]) # minimum only
    full["spec"].delete("quotas")
    full["spec"]["budget"] = "x"
    expect(described_class.validate(full).map(&:path)).to eq(["#/spec/budget"])
  end

  it "rejects malformed names, durations and channels" do
    full["metadata"]["name"] = "Bad_Name"
    full["spec"]["budget"]["max_wallclock"] = "2 hours"
    full["spec"]["output"]["slack"]["channel"] = "payments"
    paths = described_class.validate(full).map(&:path)
    expect(paths).to contain_exactly("#/metadata/name", "#/spec/budget/max_wallclock", "#/spec/output/slack/channel")
  end
end

RSpec.describe Fleet::Schema::ToolSchema do
  let(:tool) { Marshal.load(Marshal.dump(AgentFixture::TEAM_TOOL)) }

  it "accepts a full entry and the built-in catalog files" do
    expect(described_class.validate(tool)).to eq([])
    Dir.glob(File.join(Fleet::Controller::Catalog::BUILTIN_DIR, "*.yaml")).each do |path|
      expect(described_class.validate(YAML.safe_load_file(path))).to eq([])
    end
  end

  it "requires a command for stdio transport and lets streamable default its url" do
    tool["spec"].delete("command")
    expect(described_class.validate(tool).map(&:to_s)).to eq(["#/spec/command: stdio transport requires command"])
    tool["spec"].delete("transport")
    expect(described_class.validate(tool)).to eq([])
  end

  it "rejects bad tool names, risks and empty tool maps" do
    tool["spec"]["tools"] = { "Bad-Name" => { "risk" => "high" } }
    paths = described_class.validate(tool).map(&:path)
    expect(paths).to include("#/spec/tools/Bad-Name", "#/spec/tools/Bad-Name/risk")
    tool["spec"]["tools"] = {}
    expect(described_class.validate(tool).map(&:path)).to eq(["#/spec/tools"])
  end

  it "tolerates non-object documents and specs" do
    expect(described_class.validate([]).size).to eq(1)
    expect(described_class.validate(tool.merge("spec" => 1)).size).to eq(1)
  end
end

# typed: false
# frozen_string_literal: true

require "fleet/controller"
require "support/agent_fixture"

RSpec.describe Fleet::Controller::Validator::FlowChecks do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:catalog) { Fleet::Controller::Catalog.load(root) }
  let(:introspector) { AgentFixture::FakeIntrospector.new }
  let(:stub) { ENV.fetch("FLEET_APPA_BIN") }
  let(:log) { File.join(root, "appa.log") }
  let(:policy_test) { { "tests/policy/basic.appa" => "session\n" } }

  after do
    FileUtils.rm_rf(root)
    ENV.delete("APPA_STUB_LOG")
    ENV.delete("APPA_STUB_FAIL")
  end

  define_method(:validate) do |yaml = AgentFixture::FULL_AGENT, files: {}, appa: Fleet::Controller::AppaCli.from_env|
    dir = AgentFixture.write_agent(File.join(root, "agents", "a"), yaml: yaml,
                                                                   files: AgentFixture.default_files(yaml).merge(files))
    Fleet::Controller::Validator.validate(dir, catalog, introspector: introspector, repo_root: root, appa: appa)
  end

  define_method(:issues) { |result| result.errors.map(&:to_s) + result.warnings.map(&:to_s) }

  it "runs appa describe --check on the generated policy and appa replay over tests/policy" do
    ENV["APPA_STUB_LOG"] = log
    result = validate(files: policy_test)
    expect(result.errors).to eq([])
    calls = File.readlines(log, chomp: true)
    expect(calls.first).to match(%r{\Adescribe --config \S+/appa\.toml --adapter kagent --check\z})
    expect(calls.last).to match(%r{\Areplay --config \S+/appa\.toml \S+/agents/a/tests/policy\z})
  end

  it "reports describe and replay failures with the CLI output" do
    ENV["APPA_STUB_FAIL"] = "describe"
    expect(issues(validate(files: policy_test)).join("\n"))
      .to match(/error: appa\.toml: appa describe --check failed:\nOpenAPPA world\n.*\(invalid\)/m)
    ENV["APPA_STUB_FAIL"] = "replay"
    expect(issues(validate(files: policy_test)).join("\n"))
      .to match(%r{error: tests/policy: appa replay failed:\n\S+basic\.appa:1: stub: got allow, want deny\n})
    ENV["APPA_STUB_FAIL"] = "replay-cannot-run"
    expect(issues(validate(files: policy_test)).join("\n"))
      .to include("error: tests/policy: appa replay could not run:\n")
  end

  it "warns when the agent has no replay files" do
    expect(issues(validate(files: { "tests/policy/README.md" => "notes\n" }))).to include(
      "warning: tests/policy: no appa replay files; information-flow behavior is untested"
    )
    expect(issues(validate)).to include(
      "warning: tests/policy: no appa replay files; information-flow behavior is untested"
    )
  end

  it "skips with a warning when appa is missing, and fails when it is required" do
    missing = Fleet::Controller::AppaCli.new(binary: "appa", path: root)
    expect(issues(validate(appa: missing))).to include(
      "warning: appa.toml: appa not found; skipped `appa describe --check` and `appa replay` " \
      "(install OpenAPPA 0.38.1 at 790a2de; required in CI)"
    )
    required = Fleet::Controller::AppaCli.from_env("FLEET_REQUIRE_APPA" => "1", "PATH" => root)
    expect(required.required?).to be(true)
    expect(validate(appa: required).errors.map(&:path)).to eq(["appa.toml"])
  end

  it "flags incomplete catalog contracts and remedies the platform does not define" do
    yaml = Marshal.load(Marshal.dump(AgentFixture::FULL_AGENT))
    yaml["spec"]["tools"]["mcp"] = [{ "ref" => "forge", "allow" => %w[get_pr merge_pr uncontracted],
                                      "credentials" => ["gh"] }]
    yaml["spec"]["credentials"] << { "name" => "gh", "engine" => "github", "repos" => ["org/x"],
                                     "permissions" => { "contents" => "read" } }
    yaml["spec"]["policy"]["authorities"] = ["nope"]
    expect(issues(validate(yaml))).to include(
      "error: #/spec/tools: OpenAPPA contract for forge__get_pr is incomplete: missing effects",
      "error: #/spec/tools: OpenAPPA contract for forge__merge_pr is incomplete: missing delta",
      "error: #/spec/tools/mcp/0/allow: forge.uncontracted has no OpenAPPA contract in the catalog"
    )
    expect(issues(validate(yaml)).grep(/uncontracted is incomplete/)).to eq([])
    yaml["spec"]["tools"]["mcp"] = [{ "ref" => "forge", "allow" => %w[get_pr], "credentials" => ["gh"] }]
    expect(issues(validate(yaml))).to include("error: #/spec/policy: authority nope is not defined in policies/appa")
  end

  describe Fleet::Controller::AppaCli do
    it "finds the binary by absolute path or on PATH" do
      expect(described_class.new(binary: stub).resolve).to eq(stub)
      expect(described_class.new(binary: "/nonexistent/appa").available?).to be(false)
      expect(described_class.new(binary: "appa", path: "#{root}:#{File.dirname(stub)}").resolve).to eq(stub)
      expect(described_class.from_env({}).binary).to eq("appa")
    end
  end
end

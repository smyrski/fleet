# typed: false
# frozen_string_literal: true

require "json"
require "stringio"
require "yaml"
require "fleet/cli"
require "support/agent_fixture"
require "support/agent_test_env"

RSpec.describe Fleet::CLI::Eval do
  subject(:command) { described_class.new(out: out, environment: -> { shared }) }

  let(:out) { StringIO.new }
  # The spec server outlives each command, so the CLI's shutdown is a no-op here.
  let(:shared) { Struct.new(:client) { define_method(:shutdown) { nil } }.new(AgentTestEnv.env.client) }
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:dir) { AgentFixture.write_agent(File.join(root, "agents", "full")) }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:finish) do
    { "tool_calls" => [{ "name" => "finish",
                         "arguments" => { "status" => "succeeded", "summary" => "deploy a1 rolled back" } }] }
  end
  let(:judge_reply) do
    { "match" => { "contains" => "fleet-judge" },
      "text" => '{"verdicts":[{"criterion":1,"pass":true,"reason":"a1"},{"criterion":2,"pass":false}]}' }
  end
  let(:baseline) do
    { "run_id" => "run_src", "bundle_hash" => "sha256:old", "status" => "succeeded", "turns" => 1, "tool_calls" => 1,
      "cost_micros" => 70 }
  end

  around do |example|
    WebMock.disable_net_connect!(allow_localhost: true)
    example.run
  ensure
    WebMock.disable_net_connect!
  end

  before do
    allow(Fleet::Controller::ScriptIntrospector).to receive(:new).and_return(AgentFixture::FakeIntrospector.new)
    allow(Fleet::CLI::Harness).to receive(:database_store).and_return(store)
  end

  after { FileUtils.rm_rf(root) }

  define_method(:write_case) do |name, doc|
    FileUtils.mkdir_p(File.join(dir, "tests", "cases"))
    File.write(File.join(dir, "tests", "cases", "#{name}.yaml"), YAML.dump(doc))
  end

  define_method(:recorded) do |extra = {}|
    { "model" => [finish, judge_reply], "rubric" => ["names the deploy", "links a write-up"],
      "expect" => { "status" => "succeeded" }, "baseline" => baseline }.merge(extra)
  end

  it "replays a recorded case, judges it, compares it to the baseline and records the result" do
    write_case("rec", recorded)
    expect(command.run([dir, "--json", "--database-url", "postgres://x/y"])).to eq(0)
    report = JSON.parse(out.string)
    expect(report.slice("agent", "mode", "passed")).to eq("agent" => "payments/full", "mode" => "replay",
                                                          "passed" => true)
    expect(report["bundle_hash"]).to match(/\Asha256:\h{64}\z/)
    result = report["cases"].first
    expect(result.slice("name", "passed", "status", "turns", "score_bps"))
      .to eq("name" => "rec", "passed" => true, "status" => "succeeded", "turns" => 1, "score_bps" => 5000)
    expect(result["deltas"]).to eq("turns" => 0, "tool_calls" => 0, "cost_micros" => result["cost_micros"] - 70)
    agent = Fleet::Contracts::AgentRef.new(team: "payments", name: "full")
    rows = store.releases.eval_results(agent, bundle_hash: report["bundle_hash"])
    expect(rows.map { |r| [r.eval_id, r.case_name, r.mode, r.source_run_id, r.passed, r.score_bps] })
      .to eq([[report["eval_id"], "rec", "replay", "run_src", true, 5000]])
  end

  it "fails a case whose rubric score is below --min-score and prints text" do
    write_case("rec", recorded)
    expect(command.run([dir, "--min-score", "60", "--judge", "default-fast"])).to eq(1)
    expect(out.string).to include("FAIL rec (succeeded, 1 turns, 1 tool calls", "score 50%", "fail 2. links a write-up")
      .and match(/1 case\(s\), 1 failed; eval eval_\h+ of sha256:\h+ \(replay\)\n\z/)
  end

  it "calls a live model through an already-scripted fake and counts unreplayed tool calls" do
    write_case("rec", recorded("model" => [{ "text" => "recorded turn, not served" }]))
    live = [{ "tool_calls" => [{ "name" => "shell", "arguments" => { "command" => "jq . /dev/null" } }] }, finish]
    AgentTestEnv.model.load(Fleet::Testing::FakeLLM::Script.parse("name" => "live",
                                                                  "responses" => live + [judge_reply]))
    args = [dir, "--mode", "live", "--fake-llm", AgentTestEnv.model.url, "--case", "rec", "--timeout", "30"]
    expect(command.run(args)).to eq(0)
    expect(out.string).to include("PASS rec (succeeded, 2 turns, 2 tool calls", "score 50%", "1 unreplayed")
  end

  it "routes a live eval through the production router without a fake" do
    write_case("rec", recorded("model" => []))
    AgentTestEnv.model.load(Fleet::Testing::FakeLLM::Script.parse("name" => "live",
                                                                  "responses" => [
                                                                    finish, judge_reply
                                                                  ]))
    AgentTestEnv.routed do |router|
      live = described_class.new(out: out, environment: -> { shared }, live_router: -> { router })
      expect(live.run([dir, "--mode", "live"])).to eq(0)
    end
    expect(out.string).to include("PASS rec", "(live)")
  end

  it "runs on an existing Temporal server in its own namespace" do
    write_case("rec", recorded)
    args = [dir, "--temporal", AgentTestEnv.address, "--namespace", "fleet-eval-spec", "--catalog", root]
    expect(described_class.new(out: out).run(args)).to eq(0)
    allow(Fleet::CLI::Test).to receive(:connect).and_raise(RuntimeError, "no temporal")
    expect { command.run(args) }.to raise_error(RuntimeError, "no temporal")
  end

  it "builds the production router from the environment" do
    allow(Fleet::Brain::Worker).to receive(:configure_llm)
    expect(described_class.live_router({})).to be_a(Fleet::Brain::ModelRouter)
    expect(Fleet::Brain::Worker).to have_received(:configure_llm)
  end

  it "reports usage errors, invalid agents and catalog errors" do
    expect { expect(command.run([])).to eq(2) }.to output(/usage: fleet eval/).to_stderr
    expect { expect(command.run([dir])).to eq(2) }.to output(/no cases under/).to_stderr
    write_case("rec", recorded)
    expect { expect(command.run([dir, "--mode", "bogus"])).to eq(2) }.to output(/invalid argument: --mode bogus/)
      .to_stderr
    File.write(File.join(dir, "agent.md"), "")
    expect { expect(command.run([dir])).to eq(1) }.to output(/instructions are empty/).to_stderr
    AgentFixture.write_repo_root(root, tool_yaml: { "kind" => "Tool" }, tool_name: "bad")
    expect { expect(command.run([dir, "--catalog", root])).to eq(1) }.to output(/not a valid tool entry/).to_stderr
  end
end

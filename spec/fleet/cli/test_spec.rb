# typed: false
# frozen_string_literal: true

require "json"
require "stringio"
require "tempfile"
require "yaml"
require "fleet/cli"
require "support/agent_fixture"
require "support/agent_test_env"

RSpec.describe Fleet::CLI::Test do
  subject(:command) { described_class.new(out: out, environment: -> { shared }) }

  let(:out) { StringIO.new }
  # The spec server outlives each command, so the CLI's shutdown is a no-op here.
  let(:shared) { Struct.new(:client) { define_method(:shutdown) { nil } }.new(AgentTestEnv.env.client) }
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:dir) { AgentFixture.write_agent(File.join(root, "agents", "full")) }

  after { FileUtils.rm_rf(root) }

  # The brain calls the fake LLM on localhost.
  around do |example|
    WebMock.disable_net_connect!(allow_localhost: true)
    example.run
  ensure
    WebMock.disable_net_connect!
  end

  define_method(:write_case) do |name, doc|
    FileUtils.mkdir_p(File.join(dir, "tests", "cases"))
    File.write(File.join(dir, "tests", "cases", "#{name}.yaml"), YAML.dump(doc))
  end

  context "with the fake introspector" do
    before do
      allow(Fleet::Controller::ScriptIntrospector).to receive(:new).and_return(AgentFixture::FakeIntrospector.new)
    end

    it "prints usage without an agent dir or with a bad option" do
      expect { expect(command.run([])).to eq(2) }.to output(/usage: fleet test/).to_stderr
      expect { expect(command.run([dir, "--bogus"])).to eq(2) }.to output(/invalid option: --bogus/).to_stderr
    end

    it "passes when an agent has no cases, but not when a named case is missing" do
      expect(command.run([dir, "--database-url", "postgres://unused/db"])).to eq(0)
      expect(out.string).to eq("no test cases under #{dir}/tests/cases\n")
      expect { expect(command.run([dir, "--case", "nope"])).to eq(2) }
        .to output(/no case named nope under/).to_stderr
    end

    it "reports a malformed case as a usage error" do
      write_case("broken", { "bogus" => 1 })
      expect { expect(command.run([dir])).to eq(2) }.to output(/broken.yaml: unknown keys: bogus/).to_stderr
    end

    it "refuses to run an agent that does not validate" do
      write_case("ok", {})
      File.write(File.join(dir, "agent.md"), "")
      expect { expect(command.run([dir])).to eq(1) }.to output(/error agent.md: instructions are empty/).to_stderr
    end

    it "reports catalog errors and script introspection failures" do
      write_case("ok", {})
      AgentFixture.write_repo_root(root, tool_yaml: { "kind" => "Tool" }, tool_name: "bad")
      expect { expect(command.run([dir, "--catalog", root])).to eq(1) }.to output(/not a valid tool entry/).to_stderr
      FileUtils.rm_rf(File.join(root, "tools", "bad"))
      allow(Fleet::Controller::Resolver).to receive(:resolve)
        .and_raise(Fleet::Controller::ScriptIntrospector::Error, "untyped parameter")
      expect do
        expect(command.run([dir])).to eq(1)
      end.to output(%r{error #/spec/tools/scripts: untyped parameter}).to_stderr
    end

    it "prints failures and the calls of a failing case, and a terminated case with no outcome" do
      write_case("wrong_status", {
                   "model" => [{ "tool_calls" => [{ "name" => "finish", "arguments" => { "summary" => "ok" } }],
                                 "usage" => { "input_tokens" => 100_000, "output_tokens" => 100_000 } }],
                   "expect" => { "status" => "failed" }
                 })
      expect(command.run([dir])).to eq(1)
      expect(out.string).to eq(<<~TEXT)
        FAIL wrong_status (succeeded, 1 turns, 1 tool calls, $1.200000)
             - status: expected failed, got succeeded (ok)
               call toolu_fake_1_0 finish ok {"summary":"ok"}
        1 case(s), 1 failed
      TEXT

      undo = { "name" => "shell", "arguments" => { "command" => "grep -r x /tmp" } } # held for approval
      write_case("stuck", { "model" => [{ "tool_calls" => [undo] }] })
      out.truncate(0)
      out.rewind
      expect(command.run([dir, "--case", "stuck", "--timeout", "0"])).to eq(1)
      # terminated after zero or one priced model call
      expect(out.string)
        .to match(/\AFAIL stuck \(\$0\.0000[07]0\)\n     - the run did not finish within 0ms; terminated\n/)
      out.truncate(0)
      out.rewind
      expect(command.run([dir, "--case", "stuck", "--timeout", "0", "--json"])).to eq(1)
      expect(JSON.parse(out.string)["cases"].first.slice("outcome",
                                                         "passed")).to eq("outcome" => nil, "passed" => false)
    end

    it "shuts the environment down even when it cannot start" do
      write_case("ok", {})
      failing = described_class.new(out: out, environment: -> { raise "no temporal" })
      expect { failing.run([dir]) }.to raise_error(RuntimeError, "no temporal")
    end
  end

  it "runs the example agent's cases and passes" do
    expect(command.run([AgentFixture::EXAMPLE_DIR])).to eq(0)
    expect(out.string).to match(/\APASS crashloop_oom \(succeeded, 7 turns, 11 tool calls, \$0\.132760\)\n/)
    expect(out.string).to include("     write-up: checkout: checkout OOM-killed loading the price catalog " \
                                  "https://www.notion.so/fixture-page-1\n")
      .and include("PASS deploy_regression_rollback (succeeded, 6 turns, 9 tool calls, $0.000420)\n",
                   "PASS restart_spike_metrics").and end_with("3 case(s), 0 failed\n")
  end

  it "starts its own Temporal server by default and prints JSON" do
    default = described_class.new(out: out)
    expect(default.run([AgentFixture::EXAMPLE_DIR, "--case", "crashloop_oom", "--json"])).to eq(0)
    data = JSON.parse(out.string)
    expect(data.slice("agent", "passed")).to eq("agent" => "payments/k8s-alert-triage", "passed" => true)
    result = data["cases"].first
    expect(result.slice("name", "passed", "cost_micros", "failures"))
      .to eq("name" => "crashloop_oom", "passed" => true, "cost_micros" => 132_760, "failures" => [])
    expect(result["writeups"].first["template"]).to eq("investigation")
    expect(result["calls"].map { |c| c["tool"] }).to include("notion__create_writeup", "load_skill")
    expect(result["outcome"]["status"]).to eq("succeeded")
  end

  it "runs on an existing Temporal in its own namespace against a running fake LLM" do
    args = [AgentFixture::EXAMPLE_DIR, "--case", "deploy_regression_rollback", "--temporal", AgentTestEnv.address,
            "--namespace", "fleet-test-spec", "--fake-llm", AgentTestEnv.model.url]
    2.times do # the second run finds the namespace already registered
      expect(described_class.new(out: out).run(args)).to eq(0)
    end
    expect(out.string.scan("PASS deploy_regression_rollback").size).to eq(2)
  end

  describe ".connect" do
    let(:service) { double("workflow service") } # rubocop:disable RSpec/VerifiedDoubles
    let(:admin) { instance_double(Temporalio::Client, workflow_service: service) }
    let(:client) { instance_double(Temporalio::Client) }
    let(:not_found) { Temporalio::Error::RPCError.new("namespace not found", code: 5, raw_grpc_status: nil) }

    before do
      allow(Temporalio::Client).to receive(:connect).with("t:7233", "default").and_return(admin)
      allow(Temporalio::Client).to receive(:connect).with("t:7233", "ns").and_return(client)
      allow(described_class).to receive(:sleep)
    end

    it "waits until the frontend serves a namespace it just registered" do
      allow(service).to receive(:register_namespace)
      calls = 0
      allow(client).to receive(:count_workflows) { (calls += 1) == 1 ? raise(not_found) : 0 }
      expect(described_class.connect("t:7233", "ns").client).to be(client)
      expect(calls).to eq(2)
    end

    it "gives up when the namespace never appears, and on other registration errors" do
      allow(service).to receive(:register_namespace)
      allow(client).to receive(:count_workflows).and_raise(not_found)
      allow(described_class).to receive(:now_ms).and_return(0, 0, 30_001)
      expect { described_class.connect("t:7233", "ns") }.to raise_error(not_found)
      allow(service).to receive(:register_namespace).and_raise(not_found)
      expect { described_class.connect("t:7233", "ns") }.to raise_error(not_found)
    end
  end

  describe "the Postgres registry" do
    let(:boot) { Tempfile.new(["boot", ".rb"]) }
    let(:store) { Fleet::Registry::MemoryStore.new }
    let(:store_class) { Class.new.tap { |k| k.define_singleton_method(:connect) { |_url| nil } } }

    after { boot.close! }

    it "loads the boot file and shares one ActiveRecordStore across cases" do
      allow(Fleet::Registry).to receive(:const_get).and_call_original
      allow(Fleet::Registry).to receive(:const_get).with(:ActiveRecordStore).and_return(store_class)
      allow(store_class).to receive(:connect).and_return(store)
      command = described_class.new(out: out, env: { "FLEET_BOOT_FILE" => boot.path })
      options = described_class::Options.new(database_url: "postgres://x/y")
      factory = command.send(:store_factory, options)
      expect(factory.call).to be(store).and be(factory.call)
      expect(store_class).to have_received(:connect).with("postgres://x/y").once
      expect(command.send(:store_factory, described_class::Options.new).call)
        .to be_a(Fleet::Registry::MemoryStore)
    end

    it "boots Rails' environment unless FLEET_BOOT_FILE names another file" do
      expect(described_class::DEFAULT_BOOT_FILE).to end_with("config/environment.rb")
    end
  end
end

# typed: false
# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"
require "fleet/cli"
require "support/factories"

RSpec.describe Fleet::CLI::Run do
  subject(:command) { described_class.new(env: env, out: out, connect: connect, runner_factory: runner_factory) }

  let(:env) { { "USER" => "jan", "VAULT_ADDR" => "http://v", "VAULT_TOKEN" => "s.t" } }
  let(:out) { StringIO.new }
  let(:client) { typed_double(Temporalio::Client) }
  let(:connections) { [] }
  let(:connect) do
    lambda { |address, namespace|
      connections << [address, namespace]
      client
    }
  end
  let(:runner) { typed_double(Fleet::Control::LocalRunner) }
  let(:captured) { {} }
  let(:runner_factory) do
    lambda do |c, store, config|
      captured[:client] = c
      captured[:store] = store
      captured[:config] = config
      runner
    end
  end
  let(:bundle_dir) { Dir.mktmpdir("fleet-bundle") }

  before { File.write(File.join(bundle_dir, "manifest.json"), JSON.generate("plan" => Factories.run_plan.to_h)) }

  after { FileUtils.rm_rf(bundle_dir) }

  it "explains that remote runs go through the gateway" do
    expect(command.run([])).to eq(2)
    expect(out.string).to include("POST /api/runs")
  end

  it "requires --bundle with --local" do
    expect(command.run(["--local"])).to eq(2)
    expect(out.string).to include("--bundle")
  end

  it "builds the run input from the bundle and runs it locally" do
    allow(runner).to receive(:run).and_return(Fleet::Contracts::RunOutcome.new(status: "succeeded"))
    code = command.run(["--local", "--bundle", bundle_dir, "--input", '{"text":"hi"}', "--temporal", "t:7233",
                        "--namespace", "dev", "--sandbox-root", "/tmp/sbx"])
    expect(code).to eq(0)
    expect(connections).to eq([["t:7233", "dev"]])
    expect(captured[:client]).to be(client)
    expect(captured[:store]).to be_a(Fleet::Registry::MemoryStore)
    expect(captured[:config].sandbox_mode).to eq("local")
    expect(captured[:config].sandbox_root).to eq("/tmp/sbx")
    expect(captured[:config].temporal_address).to eq("t:7233")
    expect(captured[:config].vault?).to be(true)
    expect(runner).to have_received(:run) do |run_input|
      expect(run_input.run_id).to start_with("run_")
      expect(run_input.plan.agent.to_s).to eq("payments/k8s-alert-triage")
      expect(run_input.trigger.source).to eq("api")
      expect(run_input.trigger.payload).to eq("text" => "hi")
      expect(run_input.trigger.caller.id).to eq("jan")
      expect(run_input.trigger.dedupe_key).to eq("local:#{run_input.run_id}")
      expect(run_input.lineage.root_run_id).to eq(run_input.run_id)
      expect(run_input.bundle_uri).to eq("file://#{File.expand_path(bundle_dir)}")
    end
  end

  it "returns 1 when the run does not succeed and drops Vault with --no-vault" do
    allow(runner).to receive(:run).and_return(Fleet::Contracts::RunOutcome.new(status: "failed"))
    expect(command.run(["--local", "--bundle", bundle_dir, "--no-vault"])).to eq(1)
    expect(captured[:config].vault?).to be(false)
    expect(runner).to have_received(:run) { |run_input| expect(run_input.trigger.payload).to eq({}) }
  end

  it "rejects malformed input and bundles" do
    expect(command.run(["--local", "--bundle", bundle_dir, "--input", "nope"])).to eq(2)
    expect(out.string).to include("fleet run:")
    expect(command.run(["--local", "--bundle", bundle_dir, "--input", "[1]"])).to eq(2)
    expect(out.string).to include("--input must be a JSON object")
    File.write(File.join(bundle_dir, "manifest.json"), "{}")
    expect(command.run(["--local", "--bundle", bundle_dir])).to eq(2)
    expect(out.string).to include('no "plan" key')
    expect(command.run(["--local", "--bundle", "/nonexistent"])).to eq(2)
    expect(command.run(["--local", "--bogus"])).to eq(2)
    expect(out.string).to include("invalid option")
  end

  it "defaults the caller to local when USER is unset" do
    anon = described_class.new(env: {}, out: out, connect: connect, runner_factory: runner_factory)
    expect(anon.build_run_input(bundle_dir, {}).trigger.caller.id).to eq("local")
  end

  it "wires a real Temporal connection, the LocalRunner, and a brain worker factory by default" do
    allow(Temporalio::Client).to receive(:connect).and_return(client)
    allow(Fleet::Control::LocalRunner).to receive(:new).and_return(runner)
    allow(runner).to receive(:run).and_return(Fleet::Contracts::RunOutcome.new(status: "succeeded"))
    allow(Fleet::Brain::RegistryRefresh).to receive(:run).and_return(false)
    expect(described_class.new(out: out).run(["--local", "--bundle", bundle_dir])).to eq(0)
    expect(Temporalio::Client).to have_received(:connect).with("localhost:7233", "default")
    expect(Fleet::Control::LocalRunner).to have_received(:new)
      .with(client: client, store: kind_of(Fleet::Registry::MemoryStore), config: kind_of(Fleet::Control::Config),
            out: out, worker_factories: { brain: kind_of(Proc) })
  end

  it "builds the brain worker from the environment with the run's store as its registry" do
    allow(Fleet::Brain::RegistryRefresh).to receive(:run).and_return(true)
    worker = typed_double(Temporalio::Worker)
    allow(Fleet::Brain::Worker).to receive(:build).and_return(worker)
    factory = described_class.brain_factory({ "ANTHROPIC_API_KEY" => "k", "FLEET_MODEL_REGISTRY_PATH" => "tmp/x.json" })
    store = Fleet::Registry::MemoryStore.new
    expect(factory.call(client, store)).to eq(worker)
    expect(Fleet::Brain::RegistryRefresh).to have_received(:run).with(path: "tmp/x.json")
    expect(Fleet::Brain::Worker).to have_received(:build)
      .with(client: client, registry: store, router: kind_of(Fleet::Brain::ModelRouter))
  end
end

RSpec.describe Fleet::CLI do
  it "dispatches run" do
    expect { expect(described_class.run(["run"])).to eq(2) }.to output(%r{POST /api/runs}).to_stdout
  end
end

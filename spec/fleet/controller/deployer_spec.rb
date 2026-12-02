# typed: false
# frozen_string_literal: true

require "tmpdir"
require "fleet/controller/deployer"

RSpec.describe Fleet::Controller::Deployer do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:out) { Dir.mktmpdir("deployer") }
  let(:agents) { File.expand_path("../../e2e/agents", __dir__) }
  let(:agent) { Fleet::Contracts::AgentRef.new(team: "e2e", name: "e2e-canary") }

  define_method(:audits) { T.unsafe(store).instance_variable_get(:@audit) }

  after { FileUtils.rm_rf(out) }

  it "builds the bundle and registers it as the active version, audited under the actor" do
    record = described_class.new(store: store, out_dir: out, actor: "dev").deploy(File.join(agents, "e2e-echo"))
    expect([record.team, record.name]).to eq(%w[e2e e2e-echo])
    hex = record.bundle_hash.delete_prefix("sha256:")
    expect(record.bundle_uri).to eq("file://#{File.join(out, "#{hex}.tar.gz")}")
    expect(File.file?(File.join(out, "#{hex}.tar.gz"))).to be(true)
    expect(record.triggers.map { |t| t["type"] }).to eq(%w[alertmanager grafana api])
    expect(store.find_agent_version(Fleet::Contracts::AgentRef.new(team: "e2e", name: "e2e-echo"))&.bundle_hash)
      .to eq(record.bundle_hash)
    expect(audits.map { |a| [a.kind, a.actor] }).to eq([%w[version_deployed dev]])
  end

  it "starts a canary when the agent asks for one, as the platform by default" do
    deployer = described_class.new(store: store, out_dir: out)
    stable = deployer.deploy(File.join(agents, "e2e-canary"))
    candidate = deployer.deploy(File.join(agents, "e2e-canary-good"))
    rollout = store.releases.active_rollout(agent)
    expect([rollout&.stable_bundle_hash, rollout&.candidate_bundle_hash])
      .to eq([stable.bundle_hash, candidate.bundle_hash])
    expect(audits.map { |a| [a.kind, a.actor] }).to eq([%w[version_deployed platform], %w[rollout_started platform]])
  end
end

# typed: false
# frozen_string_literal: true

require "fleet"
require "fleet/rollout"
require "support/factories"

RSpec.describe Fleet::Rollout::Manager do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:agent) { Factories.agent_ref }
  let(:times) { ["2026-11-08T00:00:00Z"] }
  let(:manager) { described_class.new(store: store, clock: -> { times.last }) }
  let(:canary) do
    Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: 50, min_runs: 2, duration_seconds: 60)
  end

  define_method(:version) do |hash|
    Fleet::Registry::AgentVersionRecord.new(team: agent.team, name: agent.name, bundle_hash: hash,
                                            bundle_uri: "file:///x", plan: Factories.run_plan(bundle_hash: hash),
                                            created_at: "2026-11-08T00:00:00Z")
  end

  define_method(:finished_run) do |id, hash, status, spend: 10|
    store.create_run(Factories.run_record(run_id: id, bundle_hash: hash, status: status, spend_usd_micros: spend,
                                          started_at: "2026-11-08T00:00:30Z",
                                          lineage: Factories.lineage(root_run_id: id)))
  end

  define_method(:audits) { T.unsafe(store).instance_variable_get(:@audit) }

  define_method(:start_canary) do |spec = canary|
    manager.deploy(version("sha256:v1"), Fleet::Registry::RolloutSpec.new)
    manager.deploy(version("sha256:v2"), spec, actor: "controller")
  end

  it "audits a plain deploy and the start of a canary" do
    rollout = start_canary
    expect(rollout.candidate_bundle_hash).to eq("sha256:v2")
    expect(audits.map(&:kind)).to eq(%w[version_deployed rollout_started])
    expect(audits.first.detail).to eq("agent" => agent.to_s, "bundle_hash" => "sha256:v1", "strategy" => "replace")
    expect(audits.last.actor).to eq("controller")
    expect(audits.last.detail).to include("rollout_id" => rollout.id, "stable" => "sha256:v1", "percent" => 50)
    expect(manager.deploy(version("sha256:v2"), canary).id).to eq(rollout.id) # already the candidate
    expect(audits.last.detail).to include("rollout_id" => rollout.id, "strategy" => "canary")
  end

  it "holds, then rolls a failing candidate back automatically" do
    rollout = start_canary
    finished_run("s1", "sha256:v1", "succeeded")
    finished_run("c1", "sha256:v2", "failed")
    expect(manager.sweep).to eq([])
    expect(manager.status(rollout).reason).to eq("1 of 2 canary runs finished")
    finished_run("c2", "sha256:v2", "failed")
    decided = manager.sweep
    expect(decided.map { |s| [s.decision, s.reason] })
      .to eq([["rollback", "failure rate 100% vs stable 0% (allowed +5 points)"]])
    expect(store.find_agent_version(agent).bundle_hash).to eq("sha256:v1")
    expect(audits.last.kind).to eq("rollout_rolled_back")
    expect(audits.last.detail["candidate_stats"]).to include("finished" => 2, "failed" => 2)
  end

  it "promotes a healthy candidate after its period and leaves manual-only rollouts alone" do
    rollout = start_canary
    %w[c1 c2].each { |id| finished_run(id, "sha256:v2", "succeeded") }
    finished_run("s1", "sha256:v1", "succeeded")
    expect(manager.status(rollout).decision).to eq("hold")
    times << "2026-11-08T00:01:00Z"
    expect(manager.sweep.map(&:decision)).to eq(["promote"])
    expect(store.find_agent_version(agent).bundle_hash).to eq("sha256:v2")
    expect(audits.last.kind).to eq("rollout_promoted")

    manual = start_canary(Fleet::Registry::RolloutSpec.from_hash(canary.to_h.merge("auto" => false)))
    expect(manual.stable_bundle_hash).to eq("sha256:v1") # the replace deploy of v1 made it active again
    expect(manager.sweep).to eq([])
  end

  it "reports a sweep that lost the decision to someone else as nothing decided" do
    start_canary
    %w[c1 c2].each { |id| finished_run(id, "sha256:v2", "failed") }
    allow(store.releases).to receive(:decide_rollout).and_return(false)
    expect(manager.sweep).to eq([])
  end

  it "promotes and rolls back by hand, with a default or given reason" do
    start_canary
    promoted = manager.promote(agent, actor: "alice")
    expect(promoted.to_h).to include("status" => "promoted", "actor" => "alice", "reason" => "manual promotion")
    expect { manager.promote(agent, actor: "alice") }.to raise_error(described_class::Error, /no active canary/)
    manager.deploy(version("sha256:v3"), canary)
    rolled = manager.rollback(agent, actor: "bob", reason: "looks off")
    expect(rolled.to_h).to include("status" => "rolled_back", "actor" => "bob", "reason" => "looks off")
    expect(store.find_agent_version(agent).bundle_hash).to eq("sha256:v2")
  end

  it "refuses a manual decision that lost a race" do
    start_canary
    allow(store.releases).to receive(:decide_rollout).and_return(false)
    expect { manager.rollback(agent, actor: "bob") }.to raise_error(described_class::Error, /decided concurrently/)
  end

  it "pins a registered version and refuses an unknown one" do
    start_canary
    manager.pin(agent, "sha256:v2", actor: "oncall")
    expect(store.find_agent_version(agent).bundle_hash).to eq("sha256:v2")
    expect(audits.last.to_h).to include("kind" => "version_pinned", "actor" => "oncall")
    expect { manager.pin(agent, "sha256:nope", actor: "oncall") }.to raise_error(described_class::Error, /no version/)
  end

  it "uses the wall clock by default" do
    expect(described_class::CLOCK.call).to match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/)
  end
end

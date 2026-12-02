# typed: false
# frozen_string_literal: true

require "fleet"
require "fleet/rollout"
require "support/factories"

RSpec.describe Fleet::Rollout::Router do
  let(:spec) { Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: 30) }

  define_method(:rollout) do |id = "ro_1", percent: 30|
    Fleet::Registry::RolloutRecord.new(id: id, agent: Factories.agent_ref, stable_bundle_hash: "sha256:v1",
                                       candidate_bundle_hash: "sha256:v2",
                                       spec: Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: percent),
                                       started_at: "2026-11-08T00:00:00Z")
  end

  it "buckets a dedupe key deterministically, salted by the rollout" do
    first = described_class.bucket("ro_1", "alert:x")
    expect(described_class.bucket("ro_1", "alert:x")).to eq(first)
    expect(first).to be_between(0, 9_999)
    buckets = (1..50).map { |i| described_class.bucket("ro_1", "k#{i}") }
    expect(buckets).not_to eq((1..50).map { |i| described_class.bucket("ro_2", "k#{i}") })
  end

  it "sends roughly `percent` of keys to the candidate and always the same keys" do
    keys = (1..2000).map { |i| "evt_#{i}" }
    share = keys.count { |k| described_class.candidate?(rollout, k) }
    expect(share).to be_between(500, 700)
    picked = keys.select { |k| described_class.candidate?(rollout, k) }
    expect(keys.select { |k| described_class.candidate?(rollout, k) }).to eq(picked)
    expect(keys.none? { |k| described_class.candidate?(rollout(percent: 0), k) }).to be(true)
    expect(keys.all? { |k| described_class.candidate?(rollout(percent: 100), k) }).to be(true)
  end
end

RSpec.describe Fleet::Rollout::Selector do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:agent) { Factories.agent_ref }
  let(:selector) { described_class.new(store) }

  define_method(:version) do |hash|
    Fleet::Registry::AgentVersionRecord.new(team: agent.team, name: agent.name, bundle_hash: hash,
                                            bundle_uri: "file:///x", plan: Factories.run_plan(bundle_hash: hash),
                                            created_at: "2026-11-08T00:00:00Z")
  end

  it "returns nothing without a version and the active version without a rollout" do
    expect(selector.select(agent, "k")).to be_nil
    store.releases.deploy(version("sha256:v1"), spec: Fleet::Registry::RolloutSpec.new, rollout_id: "x", now: "t")
    selection = selector.select(agent, "k")
    expect([selection.version.bundle_hash, selection.rollout_id, selection.arm]).to eq(["sha256:v1", nil, nil])
    expect(selection.audit_detail).to eq({})
  end

  it "routes each key to the arm the router picks during a canary" do
    store.releases.deploy(version("sha256:v1"), spec: Fleet::Registry::RolloutSpec.new, rollout_id: "x", now: "t")
    rollout = store.releases.deploy(version("sha256:v2"),
                                    spec: Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: 50),
                                    rollout_id: "ro_sel", now: "t")
    keys = (1..40).map { |i| "k#{i}" }
    picked = keys.to_h { |k| [k, selector.select(agent, k)] }
    keys.each do |k|
      candidate = Fleet::Rollout::Router.candidate?(rollout, k)
      expect(picked[k].version.bundle_hash).to eq(candidate ? "sha256:v2" : "sha256:v1")
      expect(picked[k].audit_detail).to eq("rollout_id" => "ro_sel",
                                           "rollout_arm" => candidate ? "candidate" : "stable")
    end
    expect(picked.values.map(&:arm).uniq).to contain_exactly("stable", "candidate")
  end

  it "falls back to the active version when a rollout names a version that is not registered" do
    store.releases.deploy(version("sha256:v1"), spec: Fleet::Registry::RolloutSpec.new, rollout_id: "x", now: "t")
    ghost = Fleet::Registry::RolloutRecord.new(id: "ro_g", agent: agent, stable_bundle_hash: "sha256:gone",
                                               candidate_bundle_hash: "sha256:gone",
                                               spec: Fleet::Registry::RolloutSpec.new, started_at: "t")
    allow(store.releases).to receive(:active_rollout).and_return(ghost)
    expect(selector.select(agent, "k").version.bundle_hash).to eq("sha256:v1")
  end
end

# typed: false
# frozen_string_literal: true

require "fleet"
require "support/factories"

# Behavioral contract of Fleet::Registry::Releases (store.releases) for every store. The
# host group defines `store`.
RSpec.shared_examples "registry releases" do
  let(:agent) { Factories.agent_ref }
  let(:releases) { store.releases }
  let(:canary) { Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: 50, min_runs: 2) }
  let(:replace) { Fleet::Registry::RolloutSpec.new }

  define_method(:version) do |hash, agent_ref: agent|
    Fleet::Registry::AgentVersionRecord.new(team: agent_ref.team, name: agent_ref.name, bundle_hash: hash,
                                            bundle_uri: "file:///#{hash}", plan: Factories.run_plan(bundle_hash: hash),
                                            created_at: "2026-11-08T00:00:00Z")
  end

  define_method(:deploy) do |hash, spec, id: "ro_#{hash}", now: "2026-11-08T00:00:00Z"|
    releases.deploy(version(hash), spec: spec, rollout_id: id, now: now)
  end

  define_method(:active_hash) { store.find_agent_version(agent)&.bundle_hash }

  describe "deploy" do
    it "makes a replace deploy (or a first canary) the active version and starts no rollout" do
      expect(deploy("sha256:v1", canary)).to be_nil # nothing to compare a canary against yet
      expect(active_hash).to eq("sha256:v1")
      expect(deploy("sha256:v2", replace)).to be_nil
      expect(active_hash).to eq("sha256:v2")
      expect(releases.active_rollouts).to eq([])
    end

    it "registers a canary inactive with a rollout from the active version, and keeps it on a re-deploy" do
      deploy("sha256:v1", replace)
      rollout = deploy("sha256:v2", canary, now: "2026-11-08T01:00:00Z")
      expect(rollout.to_h).to include("id" => "ro_sha256:v2", "stable_bundle_hash" => "sha256:v1",
                                      "candidate_bundle_hash" => "sha256:v2", "status" => "active",
                                      "started_at" => "2026-11-08T01:00:00Z")
      expect(rollout.spec.percent).to eq(50)
      expect(active_hash).to eq("sha256:v1")
      expect(store.find_agent_version(agent, bundle_hash: "sha256:v2").active).to be(false)
      expect(releases.active_rollout(agent).id).to eq(rollout.id)
      expect(deploy("sha256:v2", canary, id: "ro_again").id).to eq(rollout.id)
      expect(releases.active_rollouts.map(&:id)).to eq([rollout.id])
    end

    it "supersedes an active canary with a newer canary or a replace deploy" do
      deploy("sha256:v1", replace)
      deploy("sha256:v2", canary, now: "2026-11-08T01:00:00Z")
      third = deploy("sha256:v3", canary, now: "2026-11-08T02:00:00Z")
      expect(third.stable_bundle_hash).to eq("sha256:v1")
      deploy("sha256:v4", replace, now: "2026-11-08T03:00:00Z")
      expect(active_hash).to eq("sha256:v4")
      expect(releases.active_rollout(agent)).to be_nil
      history = releases.rollouts(agent)
      expect(history.map { |r| [r.id, r.status, r.actor] })
        .to eq([["ro_sha256:v3", "superseded", "platform"], ["ro_sha256:v2", "superseded", "platform"]])
      expect(history.first.decided_at).to eq("2026-11-08T03:00:00Z")
    end
  end

  describe "decisions" do
    before do
      deploy("sha256:v1", replace)
      deploy("sha256:v2", canary)
    end

    it "promotes the candidate once; a second decision loses" do
      expect(releases.decide_rollout("ro_sha256:v2", status: "promoted", actor: "u1", reason: "ok",
                                                     now: "2026-11-08T05:00:00Z")).to be(true)
      expect(active_hash).to eq("sha256:v2")
      expect(store.find_agent_version(agent, bundle_hash: "sha256:v1").active).to be(false)
      expect(releases.decide_rollout("ro_sha256:v2", status: "rolled_back", actor: "u2", reason: "late",
                                                     now: "2026-11-08T05:00:01Z")).to be(false)
      expect(releases.rollouts(agent).first.to_h)
        .to include("status" => "promoted", "actor" => "u1", "reason" => "ok", "decided_at" => "2026-11-08T05:00:00Z")
      expect(releases.decide_rollout("ro_unknown", status: "promoted", actor: "u", reason: "", now: "x")).to be(false)
    end

    it "rolls back, leaving the stable version active" do
      expect(releases.decide_rollout("ro_sha256:v2", status: "rolled_back", actor: "platform", reason: "bad",
                                                     now: "2026-11-08T05:00:00Z")).to be(true)
      expect(active_hash).to eq("sha256:v1")
      expect(releases.active_rollout(agent)).to be_nil
    end

    it "pins a registered version, superseding the canary, and refuses an unknown one" do
      expect(releases.pin(agent, "sha256:v2", actor: "u1", now: "2026-11-08T06:00:00Z")).to be(true)
      expect(active_hash).to eq("sha256:v2")
      expect(releases.rollouts(agent).first.to_h).to include("status" => "superseded", "actor" => "u1",
                                                             "reason" => "pinned sha256:v2")
      expect(releases.pin(agent, "sha256:v1", actor: "u1", now: "2026-11-08T06:00:01Z")).to be(true) # no rollout
      expect(active_hash).to eq("sha256:v1")
      expect(releases.pin(agent, "sha256:nope", actor: "u1", now: "x")).to be(false)
    end
  end

  describe "version_stats" do
    define_method(:run) do |id, status, root: id, **overrides|
      fields = { bundle_hash: "sha256:v1", started_at: "2026-11-08T01:00:00Z", spend_usd_micros: 0 }.merge(overrides)
      store.create_run(Factories.run_record(run_id: id, status: status, lineage: Factories.lineage(root_run_id: root),
                                            **fields))
    end

    define_method(:approval) do |id, run_id, approved|
      call = Fleet::Contracts::ToolCall.new(id: "c_#{id}", name: "shell", arguments: {})
      req = Fleet::Contracts::ApprovalRequest.new(id: id, run_id: run_id, turn: 1, call: call, reason: "r",
                                                  expires_at: "2026-11-09T00:00:00Z")
      unless approved.nil?
        decision = Fleet::Contracts::ApprovalDecision.new(request_id: id, approved: approved, approver: "u")
      end
      store.record_approval(Fleet::Registry::ApprovalRecord.new(request: req, decision: decision,
                                                                created_at: "2026-11-08T01:00:00Z"))
    end

    it "tallies the root runs of one bundle since a time, and the approvals of the finished ones" do
      run("r1", "succeeded", spend_usd_micros: 100)
      run("r2", "failed", spend_usd_micros: 50)
      run("r3", "budget_exhausted", spend_usd_micros: 70)
      run("r4", "canceled", spend_usd_micros: 999)
      run("r5", "running")
      run("r6", "succeeded", started_at: "2026-11-07T00:00:00Z", spend_usd_micros: 999) # before the rollout
      run("r7", "succeeded", bundle_hash: "sha256:v2", spend_usd_micros: 999) # another version
      run("r8", "succeeded", root: "r1", spend_usd_micros: 999) # a subagent run
      approval("a1", "r1", true)
      approval("a2", "r2", false)
      approval("a3", "r2", nil)
      approval("a4", "r5", false) # still running: not counted
      stats = releases.version_stats(agent, "sha256:v1", since: "2026-11-08T00:00:00Z")
      expect(stats.to_h).to eq("bundle_hash" => "sha256:v1", "finished" => 3, "succeeded" => 1, "failed" => 2,
                               "running" => 1, "spend_usd_micros" => 220, "approvals" => 3, "denials" => 1)
    end
  end

  describe "eval results" do
    define_method(:result) do |eval_id, case_name, passed, hash: "sha256:v2"|
      Fleet::Registry::EvalResultRecord.new(
        eval_id: eval_id, agent: agent, bundle_hash: hash, case_name: case_name, mode: "replay", passed: passed,
        score_bps: 7500, status: "succeeded", turns: 2, tool_calls: 1, cost_usd_micros: 42,
        baseline: { "turns" => 2 }, failures: passed ? [] : ["status"], judge: [{ "criterion" => 1, "pass" => true }],
        created_at: "2026-11-08T00:00:00Z"
      )
    end

    it "stores results idempotently and gates on the latest eval of the bundle" do
      expect(releases.eval_passed?(agent, "sha256:v2")).to be(false) # no eval yet
      releases.record_eval_result(result("ev1", "a", false))
      releases.record_eval_result(result("ev1", "a", true)) # rewritten in place
      releases.record_eval_result(result("ev1", "b", true))
      releases.record_eval_result(result("ev0", "a", false, hash: "sha256:v9"))
      stored = releases.eval_results(agent, bundle_hash: "sha256:v2")
      expect(stored.map { |r| [r.eval_id, r.case_name, r.passed] }).to contain_exactly(["ev1", "a", true],
                                                                                       ["ev1", "b", true])
      expect(stored.first.to_h).to include("score_bps" => 7500, "baseline" => { "turns" => 2 },
                                           "judge" => [{ "criterion" => 1, "pass" => true }])
      expect(releases.eval_passed?(agent, "sha256:v2")).to be(true)
      releases.record_eval_result(result("ev2", "a", false))
      expect(releases.eval_passed?(agent, "sha256:v2")).to be(false)
    end
  end

  it "finds a trigger event by id" do
    event = Factories.trigger_event(id: "evt_find")
    store.record_trigger_event(Fleet::Registry::TriggerEventRecord.new(event: event, accepted: true, run_id: "r1"))
    expect(releases.trigger_event("evt_find").run_id).to eq("r1")
    expect(releases.trigger_event("evt_missing")).to be_nil
  end
end

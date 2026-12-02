# typed: false
# frozen_string_literal: true

require "open3"
require "rbconfig"

# Canary rollouts through the real gateway and control worker (design §6 "Rollout"): v1 of
# e2e-canary is live, then a v2 deployed with `metadata.rollout: canary` (50%, two runs,
# no waiting period) takes the triggers whose dedupe key hashes into its half. The control
# worker's sweep (every two seconds in e2e) rolls back a failing v2 and promotes a healthy
# one. Every version answers the shared fake LLM script by a marker in its instructions.
RSpec.describe "canary rollout end to end", :e2e do
  let(:agent) { Fleet::Contracts::AgentRef.new(team: "e2e", name: "e2e-canary") }
  let(:decision_timeout_ms) { 60_000 }

  before { fake_llm.load("canary") }

  # `count` dedupe keys of each arm under the rollout, found by the same hash the gateway uses.
  define_method(:keys_by_arm) do |rollout, prefix, count|
    keys = (1..200).map { |i| "#{prefix}-#{i}" }
    candidate, stable = keys.partition { |k| Fleet::Rollout::Router.candidate?(rollout, k) }
    { "candidate" => candidate.first(count), "stable" => stable.first(count) }
  end

  define_method(:start) do |key|
    reply = gateway.start_run("e2e", "e2e-canary", { "text" => "canary #{key}" }, dedupe_key: key)
    expect(reply.status).to eq(202), reply.body.inspect
    reply.body.fetch("run_id")
  end

  # A new event for a key whose earlier run is finished: waits for that run's workflow to
  # close first, since a still-open execution would absorb the event (USE_EXISTING).
  define_method(:start_again) do |key|
    wait_for_workflow("agent:e2e/e2e-canary:#{key}")
    start(key)
  end

  define_method(:wait_for_decision) do |rollout_id|
    E2E.wait_until(timeout_ms: decision_timeout_ms, interval_ms: 500, message: "rollout #{rollout_id} to be decided") do
      decided = store.releases.rollouts(agent).find { |r| r.id == rollout_id }
      decided if decided && decided.status != "active"
    end
  end

  define_method(:accepted_arm) do |run_id|
    audit_events(run_id).find { |e| e.kind == "trigger_accepted" }.detail.values_at("rollout_id", "rollout_arm")
  end

  define_method(:fleet_agent) do |*args|
    env = stack.process_env.except("RUBYOPT")
    cmd = ["bin/fleet", "agent", *args, "--gateway", stack.gateway_url,
           "--token", E2E::Stack::WEBHOOK_SECRETS.fetch("api"), "--json"]
    out, err, status = Open3.capture3(env, RbConfig.ruby, *cmd, chdir: E2E::ROOT)
    expect(status.exitstatus).to eq(0), "stdout: #{out}\nstderr: #{err}"
    JSON.parse(out)
  end

  it "splits triggers by dedupe key, rolls back a failing v2 and promotes a healthy one" do
    v1 = deploy_agent("e2e-canary")
    expect(store.find_agent_version(agent).bundle_hash).to eq(v1.bundle_hash)

    # ---- a failing candidate
    bad = deploy_agent("e2e-canary-bad")
    rollout = store.releases.active_rollout(agent)
    expect(rollout.to_h).to include("stable_bundle_hash" => v1.bundle_hash, "candidate_bundle_hash" => bad.bundle_hash)
    expect(rollout.spec.to_h).to include("percent" => 50, "min_runs" => 2, "duration_seconds" => 0)
    expect(store.find_agent_version(agent).bundle_hash).to eq(v1.bundle_hash) # stable stays the active version

    keys = keys_by_arm(rollout, "bad", 2)
    runs = keys.transform_values { |ks| ks.map { |k| start(k) } }
    { "stable" => [v1, "succeeded"], "candidate" => [bad, "failed"] }.each do |arm, (version, status)|
      runs.fetch(arm).each do |run_id|
        run = wait_for_run(run_id)
        expect([run.bundle_hash, run.status]).to eq([version.bundle_hash, status])
        expect(accepted_arm(run_id)).to eq([rollout.id, arm])
      end
    end

    # A retry of an event (same dedupe key) stays on the version its key hashes to.
    retried = wait_for_run(start_again(keys.fetch("stable").first))
    expect(retried.bundle_hash).to eq(v1.bundle_hash)

    decided = wait_for_decision(rollout.id)
    expect(decided.to_h).to include("status" => "rolled_back", "actor" => "platform")
    expect(decided.reason).to start_with("failure rate 100% vs stable 0%")
    expect(store.find_agent_version(agent).bundle_hash).to eq(v1.bundle_hash)
    rolled_back = Registry::AuditEvent.where(kind: "rollout_rolled_back").order(:id).last
    expect(JSON.parse(rolled_back.detail)).to include("rollout_id" => rollout.id, "candidate" => bad.bundle_hash)
    after_rollback = wait_for_run(start_again(keys.fetch("candidate").first))
    expect(after_rollback.bundle_hash).to eq(v1.bundle_hash) # the candidate's keys are back on v1

    # ---- a healthy candidate
    good = deploy_agent("e2e-canary-good")
    rollout = store.releases.active_rollout(agent)
    expect(rollout.to_h).to include("stable_bundle_hash" => v1.bundle_hash, "candidate_bundle_hash" => good.bundle_hash)
    status = fleet_agent("status", "e2e/e2e-canary")
    expect(status.dig("rollout", "rollout", "id")).to eq(rollout.id)
    expect(status["active_bundle_hash"]).to eq(v1.bundle_hash)

    keys = keys_by_arm(rollout, "good", 2)
    started = Hash.new { |h, k| h[k] = [] }
    threads = keys.flat_map { |arm, ks| ks.map { |k| Thread.new { [arm, start(k)] } } } # concurrent admission
    threads.map(&:value).each { |arm, run_id| started[arm] << run_id }
    started.each do |arm, run_ids|
      run_ids.each do |run_id|
        run = wait_for_run(run_id)
        expect([run.bundle_hash, run.status]).to eq([(arm == "candidate" ? good : v1).bundle_hash, "succeeded"])
      end
    end

    decided = wait_for_decision(rollout.id)
    expect(decided.to_h).to include("status" => "promoted", "actor" => "platform")
    expect(decided.reason).to start_with("healthy after 2 canary runs")
    expect(store.find_agent_version(agent).bundle_hash).to eq(good.bundle_hash)
    promoted = Registry::AuditEvent.where(kind: "rollout_promoted").order(:id).last
    expect(JSON.parse(promoted.detail)).to include("rollout_id" => rollout.id, "candidate" => good.bundle_hash)

    # Once promoted, every trigger runs v2, whichever half its key hashed into.
    expect(wait_for_run(start_again(keys.fetch("stable").first)).bundle_hash).to eq(good.bundle_hash)
    expect(fleet_agent("status", "e2e/e2e-canary")).to include("active_bundle_hash" => good.bundle_hash,
                                                               "rollout" => nil)
  end
end

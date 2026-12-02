# typed: false
# frozen_string_literal: true

require "fleet"
require "fleet/rollout"

RSpec.describe Fleet::Rollout::Criteria do
  let(:spec) do
    Fleet::Registry::RolloutSpec.new(strategy: "canary", min_runs: 4, duration_seconds: 60,
                                     max_failure_rate_increase_pct: 10, max_cost_increase_pct: 20,
                                     max_denial_rate_increase_pct: 10)
  end

  define_method(:stats) do |finished:, failed: 0, spend: 0, denials: 0|
    Fleet::Registry::VersionStats.new(bundle_hash: "h", finished: finished, failed: failed,
                                      succeeded: finished - failed, spend_usd_micros: spend, denials: denials)
  end

  define_method(:decide) do |stable, candidate, elapsed_ms: 60_000, eval_passed: true, with: spec|
    described_class.decide(with, stable, candidate, elapsed_ms: elapsed_ms, eval_passed: eval_passed)
  end

  it "holds until the candidate has min_runs finished runs" do
    decision = decide(stats(finished: 10), stats(finished: 3, failed: 3))
    expect([decision.action, decision.reason]).to eq(["hold", "3 of 4 canary runs finished"])
  end

  it "rolls back on a failure rate above the stable rate plus the margin" do
    decision = decide(stats(finished: 10, failed: 1), stats(finished: 4, failed: 1))
    expect(decision.action).to eq("rollback")
    expect(decision.reason).to eq("failure rate 25% vs stable 10% (allowed +10 points)")
    expect(decide(stats(finished: 10, failed: 2), stats(finished: 4, failed: 1)).action).to eq("promote") # 25 <= 30
  end

  it "compares against zero, and skips cost, without finished stable runs" do
    expect(decide(stats(finished: 0), stats(finished: 4, failed: 1)).action).to eq("rollback")
    expect(decide(stats(finished: 0), stats(finished: 10, failed: 1, spend: 10**9)).action).to eq("promote")
  end

  it "rolls back on a denial rate above the stable rate plus the margin" do
    decision = decide(stats(finished: 4), stats(finished: 4, denials: 1))
    expect(decision.action).to eq("rollback")
    expect(decision.reason).to eq("denial rate 25% vs stable 0% (allowed +10 points)")
  end

  it "rolls back on a mean cost above the stable mean plus the allowed increase" do
    decision = decide(stats(finished: 4, spend: 400), stats(finished: 4, spend: 484))
    expect(decision.reason).to eq("mean cost 121 vs stable 100 micro-USD per run (allowed +20%)")
    expect(decide(stats(finished: 4, spend: 400), stats(finished: 4, spend: 480)).action).to eq("promote")
  end

  it "holds a healthy canary until its period ends and, with require_eval, until an eval passed" do
    held = decide(stats(finished: 4), stats(finished: 4), elapsed_ms: 58_500)
    expect([held.action, held.reason]).to eq(["hold", "healthy; 2s of the canary period left"])
    gated = Fleet::Registry::RolloutSpec.from_hash(spec.to_h.merge("require_eval" => true))
    waiting = decide(stats(finished: 4), stats(finished: 4), eval_passed: false, with: gated)
    expect(waiting.reason).to eq("healthy; waiting for a passing replay eval of the candidate")
    promoted = decide(stats(finished: 4, spend: 40), stats(finished: 4, spend: 40), with: gated)
    expect(promoted.action).to eq("promote")
    expect(promoted.reason).to eq("healthy after 4 canary runs (failures 0/4 vs 0/4, mean cost 10 vs 10 micro-USD)")
  end

  it "reports a zero mean and rate for no runs" do
    expect(described_class.mean(stats(finished: 0))).to eq(0)
    expect(described_class.pct(1, 0)).to eq(0)
  end
end

RSpec.describe Fleet::Registry::RolloutSpec do
  it "reads metadata: replace by default, canary options with a parsed duration" do
    expect(described_class.from_metadata({}).to_h).to include("strategy" => "replace", "percent" => 10)
    expect(described_class.from_metadata({ "rollout" => "replace", "canary" => { "percent" => 5 } }).percent).to eq(10)
    spec = described_class.from_metadata({ "rollout" => "canary",
                                           "canary" => { "percent" => 25, "duration" => "2h", "min_runs" => 3,
                                                         "require_eval" => true, "auto" => false } })
    expect(spec.to_h).to include("strategy" => "canary", "percent" => 25, "duration_seconds" => 7200,
                                 "min_runs" => 3, "require_eval" => true, "auto" => false)
    expect(spec.canary?).to be(true)
    expect(described_class.from_metadata({ "rollout" => "canary" }).duration_seconds).to eq(3600)
  end
end

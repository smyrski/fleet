# typed: false
# frozen_string_literal: true

require "fleet/agent_test"
require "support/doubles"
require "support/factories"

RSpec.describe Fleet::AgentTest::Eval do
  subject(:evaluation) do
    described_class.new(runner: runner, judge: judge, mode: "live", eval_id: "eval_1", clock: clock)
  end

  let(:clock) { -> { "2026-11-08T00:00:00Z" } }

  let(:runner) { typed_double(Fleet::AgentTest::Runner) }
  let(:judge) { typed_double(Fleet::AgentTest::Judge) }
  let(:case_class) { Fleet::AgentTest::Case }
  let(:baseline) { { "run_id" => "run_src", "turns" => 2, "tool_calls" => 3, "cost_micros" => 100, "status" => "ok" } }
  let(:test_case) { case_class.new(name: "rec", path: "rec.yaml", rubric: ["names it"], baseline: baseline) }
  let(:outcome) { Fleet::Contracts::RunOutcome.new(status: "succeeded", turns: 3, tool_calls: 2) }
  let(:verdict) { Fleet::AgentTest::Judge::Verdict.new(criterion: 1, text: "names it", pass: true) }

  define_method(:runner_result) do |outcome: self.outcome, failures: []|
    Fleet::AgentTest::Runner::Result.new(test_case: test_case, run_id: "test_1", outcome: outcome, calls: [],
                                         writeups: [], spent_micros: 150, failures: failures, unreplayed: 1)
  end

  it "scores a case: assertions, the judge's rubric score, and its measures against the baseline" do
    allow(runner).to receive(:run).with(test_case).and_return(runner_result)
    allow(judge).to receive(:score).with(["names it"], outcome)
                                   .and_return(Fleet::AgentTest::Judge::Score.new(score_bps: 10_000,
                                                                                  verdicts: [verdict]))
    result = evaluation.run(test_case)
    expect(result.to_h).to include("name" => "rec", "run_id" => "test_1", "passed" => true, "status" => "succeeded",
                                   "turns" => 3, "tool_calls" => 2, "cost_micros" => 150, "unreplayed" => 1,
                                   "score_bps" => 10_000)
    expect(result.deltas).to eq("turns" => 1, "tool_calls" => -1, "cost_micros" => 50)

    record = evaluation.record(result, agent: Factories.agent_ref, bundle_hash: "sha256:cand")
    expect(record.to_h).to include("eval_id" => "eval_1", "bundle_hash" => "sha256:cand", "case_name" => "rec",
                                   "mode" => "live", "run_id" => "test_1", "source_run_id" => "run_src",
                                   "passed" => true, "score_bps" => 10_000, "cost_usd_micros" => 150,
                                   "baseline" => baseline, "created_at" => "2026-11-08T00:00:00Z")
    expect(record.judge).to eq([verdict.to_h])
    expect(evaluation.eval_id).to eq("eval_1")
  end

  it "skips the judge without a rubric, a judge or an outcome, and fails on the runner's failures" do
    plain = case_class.new(name: "plain", path: "p.yaml")
    allow(runner).to receive(:run).and_return(runner_result(outcome: nil, failures: ["timed out"]))
    allow(judge).to receive(:score)
    result = evaluation.run(test_case)
    expect(result.to_h).to include("passed" => false, "failures" => ["timed out"], "turns" => 0, "tool_calls" => 0)
    expect(result.status).to be_nil
    expect(result.score_bps).to be_nil
    expect(evaluation.run(plain).deltas).to eq({})
    unjudged = described_class.new(runner: runner, judge: nil)
    allow(runner).to receive(:run).and_return(runner_result)
    expect(unjudged.run(test_case).score_bps).to be_nil
    expect(unjudged.eval_id).to match(/\Aeval_\h{16}\z/)
    expect(judge).not_to have_received(:score)
    expect(unjudged.record(unjudged.run(plain), agent: Factories.agent_ref, bundle_hash: "h").to_h)
      .to include("mode" => "replay", "created_at" => match(/\A\d{4}-/))
  end

  it "rejects an unknown mode" do
    expect { described_class.new(runner: runner, judge: nil, mode: "bogus") }
      .to raise_error(ArgumentError, "mode must be one of replay, live")
  end
end

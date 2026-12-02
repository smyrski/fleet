# typed: false
# frozen_string_literal: true

require "json"
require "stringio"
require "fleet/cli"
require "support/factories"

RSpec.describe Fleet::CLI::EvalReport do
  subject(:report) do
    described_class.new(agent: Factories.agent_ref, bundle_hash: "sha256:c", eval_id: "eval_1", mode: "replay",
                        min_score: 80)
  end

  let(:out) { StringIO.new }
  let(:result_class) { Fleet::AgentTest::Eval::CaseResult }
  let(:verdict_class) { Fleet::AgentTest::Judge::Verdict }
  let(:scored) do
    result_class.new(name: "scored", run_id: "t1", passed: true, status: "succeeded", turns: 2, tool_calls: 1,
                     cost_micros: 250, unreplayed: 2, score_bps: 7500,
                     verdicts: [verdict_class.new(criterion: 1, text: "names it", pass: true, reason: "yes"),
                                verdict_class.new(criterion: 2, text: "links it", pass: false)],
                     baseline: { "status" => "succeeded", "turns" => 2, "tool_calls" => 1, "cost_micros" => 200 })
  end
  let(:broken) do
    result_class.new(name: "broken", run_id: "t2", passed: false, failures: ["status: expected x"],
                     judge_error: "judge model failed: down", score_bps: 0)
  end
  let(:plain) { result_class.new(name: "plain", run_id: "t3", passed: true, status: "succeeded") }

  it "gates on assertions and, with a minimum, on the rubric score" do
    expect([report.ok?(scored), report.ok?(broken), report.ok?(plain)]).to eq([false, false, true])
    lenient = described_class.new(agent: Factories.agent_ref, bundle_hash: "h", eval_id: "e", mode: "live",
                                  min_score: nil)
    expect(lenient.ok?(scored)).to be(true)
  end

  it "prints a line per case with the baseline, score and judge verdicts" do
    report.text(out, [scored, broken, plain])
    expect(out.string).to eq(<<~TEXT)
      FAIL scored (succeeded, 2 turns, 1 tool calls, $0.000250; baseline succeeded, 2 turns, 1 tool calls, $0.000200; score 75%; 2 unreplayed)
           pass 1. names it (yes)
           fail 2. links it
      FAIL broken (no outcome, 0 turns, 0 tool calls, $0.000000; score 0%)
           - status: expected x
           judge: judge model failed: down
      PASS plain (succeeded, 0 turns, 0 tool calls, $0.000000)
      3 case(s), 2 failed; eval eval_1 of sha256:c (replay)
    TEXT
  end

  it "prints JSON with each case's deltas" do
    report.json(out, [scored, plain])
    data = JSON.parse(out.string)
    expect(data.slice("agent", "bundle_hash", "eval_id", "mode", "passed"))
      .to eq("agent" => "payments/k8s-alert-triage", "bundle_hash" => "sha256:c", "eval_id" => "eval_1",
             "mode" => "replay", "passed" => false)
    expect(data["cases"].first.slice("name", "score_bps", "deltas"))
      .to eq("name" => "scored", "score_bps" => 7500, "deltas" => { "turns" => 0, "tool_calls" => 0,
                                                                    "cost_micros" => 50 })
  end
end

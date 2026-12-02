# typed: false
# frozen_string_literal: true

require "fleet/agent_test"
require "support/doubles"

RSpec.describe Fleet::AgentTest::Judge do
  subject(:judge) { described_class.new(router: router, model: "default-fast") }

  let(:router) { typed_double(Fleet::Brain::ModelRouter) }
  let(:rubric) { ["names the deploy", "says it rolled back", "links a write-up"] }
  let(:outcome) do
    Fleet::Contracts::RunOutcome.new(status: "succeeded", summary: "Deploy a1b2 rolled back.",
                                     actions_taken: ["shell(kubectl rollout undo)"])
  end
  let(:requests) { [] }

  define_method(:reply) do |text|
    allow(router).to receive(:complete) do |spec:, &build|
      requests << [spec, build.call(Fleet::Brain::PromptLayout::Markers::None)]
      instance_double(Fleet::Brain::ModelRouter::Result,
                      message: RubyLLM::Message.new(role: :assistant, content: text))
    end
  end

  it "grades each criterion through the judge alias and scores the share passed" do
    reply('Sure: {"verdicts":[{"criterion":1,"pass":true,"reason":"a1b2"},' \
          '{"criterion":2,"pass":true},{"criterion":3,"pass":false,"reason":"no link"},"junk"]} done')
    score = judge.score(rubric, outcome)
    expect(score.score_bps).to eq(6666)
    expect(score.error).to be_nil
    expect(score.verdicts.map(&:to_h)).to eq([
                                               { "criterion" => 1, "text" => "names the deploy", "pass" => true,
                                                 "reason" => "a1b2" },
                                               { "criterion" => 2, "text" => "says it rolled back", "pass" => true,
                                                 "reason" => "" },
                                               { "criterion" => 3, "text" => "links a write-up", "pass" => false,
                                                 "reason" => "no link" }
                                             ])
    spec, request = requests.first
    expect([spec.primary, spec.params.max_output_tokens]).to eq(["default-fast", 1024])
    expect(request.tools).to eq({})
    system, user = request.messages
    expect(system.content).to start_with("fleet-judge: ")
    expect(user.content).to include("Run status: succeeded", "Deploy a1b2 rolled back.",
                                    "- shell(kubectl rollout undo)", "1. names the deploy", "3. links a write-up")
  end

  it "fails criteria the reply leaves out and says when there were no actions" do
    reply('{"verdicts":[{"criterion":2,"pass":true}]}')
    score = judge.score(rubric, Fleet::Contracts::RunOutcome.new(status: "failed"))
    expect(score.verdicts.map(&:pass)).to eq([false, true, false])
    expect(score.score_bps).to eq(3333)
    expect(requests.first.last.messages.last.content).to include("Actions taken:\nnone")
  end

  it "scores zero with a note when the reply is not the expected JSON" do
    ["no json here", "{not json}", '{"verdicts": "x"}', "} backwards {"].each do |text|
      reply(text)
      score = judge.score(rubric, outcome)
      expect([score.score_bps, score.verdicts]).to eq([0, []])
      expect(score.error).to start_with("judge reply is not the expected JSON: ")
    end
    expect(judge.grade([], %({"verdicts":[]})).to_h).to eq("score_bps" => 0, "verdicts" => [])
  end

  it "scores zero when the judge model cannot be reached" do
    allow(router).to receive(:complete).and_raise(Fleet::Brain::ModelRouter::RoutingError.new("down", retryable: true))
    expect(judge.score(rubric, outcome).to_h).to eq("score_bps" => 0, "verdicts" => [],
                                                    "error" => "judge model failed: down")
  end

  it "takes its alias from FLEET_JUDGE_MODEL, defaulting to the fast alias" do
    expect(described_class.model_from_env("FLEET_JUDGE_MODEL" => " judge/x ")).to eq("judge/x")
    expect(described_class.model_from_env("FLEET_JUDGE_MODEL" => "")).to eq("default-fast")
    expect(described_class.model_from_env({})).to eq("default-fast")
    expect(described_class.new(router: router).model).to eq("default-fast")
  end
end

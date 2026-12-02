# typed: false
# frozen_string_literal: true

require "fleet/agent_test"
require "support/agent_test_env"
require "support/factories"

RSpec.describe Fleet::AgentTest::Runner do
  subject(:runner) do
    described_class.new(client: AgentTestEnv.env.client, plan: gated_plan, model: AgentTestEnv.model,
                        router: router, agent_dir: AgentFixture::EXAMPLE_DIR, timeout_ms: timeout_ms)
  end

  # The example's plan with one shell pattern held for approval, so a case can script one.
  define_method(:gated_plan) do
    plan = AgentTestEnv.example_plan
    policy = plan.cli_policy.to_h.merge("require_approval" => ["^grep -r "])
    Fleet::Contracts::RunPlan.from_hash(plan.to_h.merge("cli_policy" => policy))
  end

  let(:timeout_ms) { 30_000 }
  let(:router) { routed.fetch(:router) }
  let(:routed) { {} }
  let(:case_class) { Fleet::AgentTest::Case }
  let(:rollback) { { "command" => "grep -r checkout /tmp" } }
  let(:rollback_fixture) { case_class::ToolFixture.new(tool: "shell", content: "rolled back") }

  # Every run goes through the real llm.complete to the in-process fake LLM.
  around do |example|
    AgentTestEnv.routed do |r|
      routed[:router] = r
      example.run
    end
  end

  # One fake-LLM response calling the given tools; default usage is 10 in, 5 out.
  define_method(:turn) do |*calls, **extra|
    { "tool_calls" => calls.map { |name, args| { "name" => name, "arguments" => args || {} } } }.merge(extra)
  end

  define_method(:finish) do |summary = "done"|
    turn(["finish", { "status" => "succeeded", "summary" => summary }])
  end

  define_method(:build_case) do |model: [], **fields|
    script = Fleet::Testing::FakeLLM::Script.parse("name" => "spec", "responses" => model)
    case_class.new(name: "spec", path: "spec.yaml", model: script, **fields)
  end

  it "answers a human question and an approval from the script, then checks the expectations" do
    test_case = build_case(
      source: "alertmanager", labels: { "env" => "test" }, max_turns: 5,
      model: [turn(["ask_human", { "question" => "roll back?" }]), turn(["shell", rollback]),
              finish("rolled back checkout")],
      tools: [rollback_fixture],
      humans: [case_class::HumanReply.new(from: "alice", text: "yes")],
      approvals: [case_class::Approval.new(approved: true, approver: "@payments-oncall", note: "go")],
      expect: case_class::Expectation.new(status: "succeeded", tools_called: %w[ask_human shell],
                                          summary_includes: ["rolled back"], max_cost_micros: 209)
    )
    result = runner.run(test_case)
    expect(result.outcome.status).to eq("succeeded")
    expect(result.calls.map { |c| [c.tool, c.status] }).to eq([%w[ask_human ok], %w[shell ok], %w[finish ok]])
    expect(result.calls.first.result).to eq("alice: yes")
    # claude-sonnet-5-5 at the platform's prices: 10 * $2 + 5 * $10 per million tokens, three turns
    expect(result.spent_micros).to eq(210)
    expect(result.failures).to eq(["cost_micros: 210 exceeds the maximum of 209"])
    expect(result.passed?).to be(false)
    expect(result.run_id).to start_with("test_")
  end

  it "applies the case's budget overrides to the run" do
    input = runner.run_input(build_case(max_tool_calls: 2, payload: { "text" => "hi" }))
    expect([input.plan.budget.max_turns, input.plan.budget.max_tool_calls]).to eq([60, 2])
    expect(input.trigger.payload).to eq("text" => "hi")
    expect(input.bundle_uri).to eq("file://#{AgentFixture::EXAMPLE_DIR}")
  end

  context "with a store the reaper shares" do
    let(:store) { Fleet::Registry::MemoryStore.new }
    let(:runner) do
      described_class.new(client: AgentTestEnv.env.client, plan: AgentTestEnv.example_plan, model: AgentTestEnv.model,
                          router: router, agent_dir: AgentFixture::EXAMPLE_DIR, store: -> { store })
    end

    it "records the run's workflow, its namespace, and the owning run in the memo" do
      result = runner.run(build_case(model: [{ "text" => "nothing to do" }]))
      run = store.get_run(result.run_id)
      workflow_id = "fleet-test:#{AgentTestEnv.example_plan.agent}:#{result.run_id}"
      expect(run.to_h).to include("workflow_id" => workflow_id,
                                  "workflow_namespace" => AgentTestEnv.env.client.namespace)
      expect(run.workflow_namespace).to start_with("fleet-test-ephemeral-")
      memo = AgentTestEnv.env.client.workflow_handle(workflow_id).describe.memo
      expect(memo).to eq("run_id" => result.run_id)
    end
  end

  it "succeeds when the model answers without calling a tool" do
    result = runner.run(build_case(model: [{ "text" => "nothing to do" }]))
    expect([result.outcome.status, result.outcome.summary, result.calls]).to eq(["succeeded", "nothing to do", []])
  end

  context "with a live model (no script loaded by the runner)" do
    let(:runner) do
      described_class.new(client: AgentTestEnv.env.client, plan: AgentTestEnv.example_plan, model: nil,
                          router: router, agent_dir: AgentFixture::EXAMPLE_DIR)
    end

    it "uses whatever the model answers and counts tool calls the recording has no result for" do
      live = [turn(["shell", { "command" => "jq . /dev/null" }]), finish("looked")]
      AgentTestEnv.model.load(Fleet::Testing::FakeLLM::Script.parse("name" => "live", "responses" => live))
      result = runner.run(build_case(model: [{ "text" => "never served" }]))
      expect([result.outcome.status, result.outcome.summary]).to eq(%w[succeeded looked])
      expect(result.unreplayed).to eq(1)
      expect(result.failures).to eq([])
      expect(result.calls.first.result).to eq("error: fleet test: no fixture matches this call")
    end
  end

  it "fails a case that runs out of model turns" do
    result = runner.run(build_case(model: [turn(["shell", { "command" => "jq . /dev/null" }])],
                                   tools: [case_class::ToolFixture.new(tool: "shell", content: "pods")]))
    expect(result.outcome.status).to eq("failed")
    # #3: the brain asks once more without streaming for the exact rejection (ModelRouter#streamed).
    expect(result.outcome.summary).to include("fake-llm: no scripted response matches request #3")
    expect(result.failures).to eq(["model call #2 matched no scripted response",
                                   "model call #3 matched no scripted response"])
  end

  it "cancels a run whose approval the case did not script" do
    result = runner.run(build_case(model: [turn(["shell", rollback])]))
    expect(result.failures.first)
      .to match(/requested approval test_\w+:1:toolu_fake_1_0 but the case scripts no decision/)
    expect(result.calls.first.status).to eq("error")
  end

  it "cancels a run whose human question the case did not script" do
    result = runner.run(build_case(model: [turn(["ask_human", { "question" => "?" }]), finish]))
    expect(result.failures).to eq(["the run asked a human a question but the case scripts no reply"])
    expect(result.calls.first.result).to start_with("error: run cancel requested")
  end

  context "with a short timeout" do
    let(:timeout_ms) { 0 }

    it "terminates the run and reports no outcome" do
      result = runner.run(build_case(model: [turn(["shell", rollback])]))
      expect(result.outcome).to be_nil
      expect(result.failures).to eq(["the run did not finish within 0ms; terminated"])
    end
  end

  describe "workflow edge cases" do
    let(:handle) { instance_double(Temporalio::Client::WorkflowHandle) }
    let(:client) { typed_double(Temporalio::Client) }
    let(:script) do
      Fleet::AgentTest::Script.new(build_case, run_id: "run_1", templates: {})
    end
    let(:runner) do
      described_class.new(client: client, plan: Factories.run_plan, agent_dir: "/tmp", templates: {},
                          model: AgentTestEnv.model, router: router)
    end

    it "reports a workflow failure" do
      allow(client).to receive(:start_workflow).and_return(handle)
      allow(handle).to receive(:result) do
        raise Temporalio::Error::ApplicationError, "bad input"
      rescue StandardError
        raise Temporalio::Error::WorkflowFailedError
      end
      expect(runner.send(:execute, Factories.run_input, script)).to be_nil
      expect(script.problems).to eq(["the workflow failed: bad input"])
    end

    it "reports a workflow failure without a cause" do
      allow(client).to receive(:start_workflow).and_return(handle)
      allow(handle).to receive(:result).and_raise(Temporalio::Error::WorkflowFailedError)
      runner.send(:execute, Factories.run_input, script)
      expect(script.problems).to eq(["the workflow failed: Workflow execution failed"])
    end

    it "keeps the last answer when the status query fails" do
      allow(handle).to receive(:query).and_raise(Temporalio::Error::WorkflowQueryFailedError.new("not yet"))
      expect(runner.send(:answer, handle, script, "prev")).to eq("prev")
    end

    it "answers each wait once" do
      allow(handle).to receive(:query).and_return("waiting_reason" => "waiting_human", "turn" => 1, "tool_calls" => 1)
      expect(runner.send(:answer, handle, script, "waiting_human:1:1:")).to eq("waiting_human:1:1:")
    end
  end

  describe Fleet::AgentTest::Activities::ReadMore do
    it "has no paged results to return" do
      out = described_class.new(Fleet::AgentTest::Script.new(build_case, run_id: "r", templates: {})).execute({})
      expect(out).to eq("content" => "error: fleet test fixtures have no paged results", "found" => false)
    end
  end

  describe Fleet::AgentTest::Activities::TurnEnd do
    it "has no OpenAPPA runtime to tell" do
      script = Fleet::AgentTest::Script.new(build_case, run_id: "r", templates: {})
      expect(described_class.new(script).execute({ "run_id" => "r", "turn" => 1 })).to eq("run_id" => "r", "turn" => 1)
    end
  end
end

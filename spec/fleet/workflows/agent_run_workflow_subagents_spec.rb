# typed: false
# frozen_string_literal: true

require "fleet/workflows"
require_relative "../../support/temporal_harness"
require_relative "../../support/subagent_helpers"

RSpec.describe Fleet::Workflows::AgentRunWorkflow do
  include LoopHelpers
  include SubagentHelpers
  include TemporalHarness

  let(:script) { WorkflowFakes::Script }
  let(:spec) { Fleet::Contracts::SubagentSpec.new(enabled: true, allowed: ["log-digger"]) }
  let(:input) { Factories.run_input(plan: loop_plan(subagents: spec)) }
  let(:options) { { "options" => { "subagent_stop_grace_seconds" => 1.0 } } }

  before do
    script.reset!
    script.child_plan = Factories.run_plan(agent: Factories.agent_ref(name: "log-digger"), tools: loop_tools).to_h
  end

  it "fans out to two children, takes an approval inside one, and returns both answers with their spend" do
    script.llm = [llm_out([spawn_call("a", wait: false), spawn_call("b", wait: false)]).to_h,
                  llm_out([tc("w", "await_subagents")]).to_h, llm_out([finish_call]).to_h]
    script.llm_by_run["run_1_s1"] = [llm_out([finish_call(summary: "s1 found the leak")]).to_h]
    script.llm_by_run["run_1_s2"] = [llm_out([tc("d", "k8s__delete", { "pod" => "p" })]).to_h,
                                     llm_out([finish_call(summary: "s2 deleted the pod")]).to_h]
    script.tools = [tool_out(content: "deleted").to_h]
    script.collect["run_1_s2"] = { "status" => "succeeded", "summary" => "s2 deleted the pod",
                                   "spend_usd_micros" => 250_000 }
    handle = start_run(input)
    wait_for { waiting_approval?("run_1_s2") }
    expect(handle.query("status")["subagents"].map { |s| s["run_id"] }).to contain_exactly("run_1_s1", "run_1_s2")
    child("run_1_s2").signal("approval", { "request_id" => "run_1_s2:1:d", "approved" => true, "approver" => "alice" })

    expect(handle.result).to include("status" => "succeeded", "spend_usd_micros" => 30_000 + 100_000 + 250_000)
    expect(child("run_1_s2").result).to include("status" => "succeeded", "summary" => "s2 deleted the pod")
    prepared = script.calls("subagent.prepare")
    expect(prepared.map { |p| [p["child_run_id"], p["spawn_binding"], p["_queue"]] })
      .to eq([%w[run_1_s1 run_1:1:a brain], %w[run_1_s2 run_1:1:b brain]])
    expect(prepared.first["max_usd_micros"]).to eq(2_495_000)
    expect(script.calls("tool.builtin_call").map { |c| [c["call"]["name"], c["_queue"]] })
      .to eq([%w[spawn_subagent sandbox-run_1], %w[spawn_subagent sandbox-run_1], %w[await_subagents sandbox-run_1]])
    expect(script.calls("subagent.collect").map { |c| c["run_id"] }).to contain_exactly("run_1_s1", "run_1_s2")
    answers = JSON.parse(results_of("run_1")[2])
    expect(answers.map { |a| [a["run_id"], a["summary"]] })
      .to contain_exactly(["run_1_s1", "child done"], ["run_1_s2", "s2 deleted the pod"])
    expect(script.calls("approval.request").first["request"]).to include("id" => "run_1_s2:1:d", "run_id" => "run_1_s2")
    expect(script.calls("sandbox.start").map { |c| c["task_queue"] })
      .to contain_exactly("sandbox-run_1", "sandbox-run_1_s1", "sandbox-run_1_s2")
  end

  it "passes a graceful cancel to the child it waits for, then reports the child's answer and wraps up" do
    script.llm = [llm_out([spawn_call("a")]).to_h, llm_out([], text: "Wrapping up.").to_h]
    script.llm_by_run["run_1_s1"] = [llm_out([tc("d", "k8s__delete", { "pod" => "p" })]).to_h,
                                     llm_out([], text: "child stopped").to_h]
    script.collect["run_1_s1"] = { "status" => "canceled", "summary" => "child stopped", "spend_usd_micros" => 7 }
    handle = start_run(input)
    wait_for { waiting_approval?("run_1_s1") }
    handle.signal("cancel", {}) # as the gateway forwards it, with a JSON body
    expect(handle.result).to include("status" => "canceled", "summary" => "Wrapping up.")
    expect(child("run_1_s1").result).to include("status" => "canceled", "summary" => "child stopped")
    expect(JSON.parse(results_of("run_1").first)).to include("status" => "canceled", "spend_usd_micros" => 7)
  end

  it "escalates to Temporal cancellation when a child does not stop in time" do
    script.llm = [llm_out([spawn_call("a")]).to_h, llm_out([], text: "Gave up.").to_h]
    script.llm_by_run["run_1_s1"] = [:hold]
    script.collect["run_1_s1"] = { "status" => "canceled", "summary" => "subagent ended canceled without a summary" }
    handle = start_run(input, options)
    wait_for { script.calls("llm.complete").any? { |c| c["run_id"] == "run_1_s1" } }
    handle.signal("cancel", {}) # as the gateway forwards it, with a JSON body
    expect(handle.result).to include("status" => "canceled", "summary" => "Gave up.")
    answer = JSON.parse(results_of("run_1").first)
    expect(answer["error"]).not_to be_nil
    expect { child("run_1_s1").result }.to raise_error(Temporalio::Error::WorkflowFailedError)
    expect(script.calls("sandbox.stop").map { |c| c["run_id"] }).to include("run_1_s1")
  ensure
    script.hold = false
  end

  it "cancels the tree on a hard cancel and lets each child clean up" do
    script.llm = [llm_out([spawn_call("a")]).to_h]
    script.llm_by_run["run_1_s1"] = [llm_out([tc("d", "k8s__delete", { "pod" => "p" })]).to_h]
    handle = start_run(input, { "options" => { "subagent_stop_grace_seconds" => 10.0 } })
    wait_for { waiting_approval?("run_1_s1") }
    handle.cancel
    expect { handle.result }.to raise_error(Temporalio::Error::WorkflowFailedError)
    expect { child("run_1_s1").result }.to raise_error(Temporalio::Error::WorkflowFailedError) { |e|
      expect(e.cause).to be_a(Temporalio::Error::CanceledError)
    }
    expect(script.calls("sandbox.stop").map { |c| c["run_id"] }).to contain_exactly("run_1", "run_1_s1")
    canceled = script.calls("registry.update_run").select { |c| c["changes"] == { "status" => "canceled" } }
    expect(canceled.map { |c| c["run_id"] }).to contain_exactly("run_1", "run_1_s1")
  end

  it "reports a failed check, a failed start, an unreadable record and a failed answer check to the model" do
    script.fail_once = %w[tool.builtin_call subagent.prepare subagent.collect tool.builtin_result]
    script.llm = [llm_out([spawn_call("a"), spawn_call("b"), spawn_call("c")]).to_h, llm_out([finish_call]).to_h]
    script.llm_by_run["run_1_s3"] = [llm_out([finish_call(summary: "c done")]).to_h]
    result = start_run(input).result
    expect(results_of("run_1")).to eq(
      ["error: the OpenAPPA check failed: runtime gone",
       "error: the subagent did not start: subagent payments/log-digger has no deployed version",
       "error: the OpenAPPA check of the answer failed: runtime gone"]
    )
    # The unreadable child is settled at its reservation.
    expect(result["spend_usd_micros"]).to eq(20_000 + 2_495_000)
  end
end

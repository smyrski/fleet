# typed: false
# frozen_string_literal: true

# Scenario walks through the state machine are long by nature.
# rubocop:disable RSpec/ExampleLength

require "json"
require "fleet/workflows"
require_relative "../../support/loop_helpers"
require_relative "../../support/subagent_helpers"

RSpec.describe Fleet::Workflows::Subagents do
  include LoopHelpers
  include SubagentHelpers

  let(:clock_time) { [1_000.0] }
  let(:clock) { -> { clock_time[0] } }
  let(:spec_overrides) { {} }
  let(:subagent_spec) do
    Fleet::Contracts::SubagentSpec.new(enabled: true, allowed: ["log-digger", "ops/deployer"], max_concurrent: 2,
                                       max_total: 3, **spec_overrides)
  end
  let(:lineage) { Factories.lineage }
  let(:quiet) { false }
  let(:conversation) { Fleet::Contracts::Conversation.new(type: "slack_thread", channel: "C1", thread: "1.2") }
  let(:input) do
    Factories.run_input(plan: loop_plan(subagents: subagent_spec), lineage: lineage, quiet: quiet,
                        trigger: Factories.trigger_event(conversation: conversation))
  end
  let(:loop) { Fleet::Workflows::AgentLoop.new(input, clock: clock) }
  let(:subagents) { loop.subagents }

  before { boot(loop) }

  describe "spawn_subagent with wait" do
    it "checks the call with OpenAPPA, prepares and waits for the child, then reports its settled answer" do
      turn(loop, [tc("c", "spawn_subagent", { "agent" => "log-digger", "task" => "dig", "context" => { "a" => 1 } })])
      check = loop.next_step
      expect(check.input.to_h).to include("run_id" => "run_1", "turn" => 1, "idempotency_key" => "run_1:1:c")
      expect(check.input.tool.name).to eq("spawn_subagent")
      subagents.checked(allow_out)
      started = loop.state.call_records.last
      expect(started.to_h).to include("status" => "started", "idempotency_key" => "run_1:1:c")
      expect(started.decision.action).to eq("allow")

      prepare = loop.next_step.input
      expect(prepare.to_h).to include("child_run_id" => "run_1_s1", "task" => "dig", "context" => { "a" => 1 },
                                      "max_usd_micros" => 2_495_000, "max_wallclock_seconds" => 3600,
                                      "spawn_binding" => "run_1:1:c")
      expect(prepare.agent.to_s).to eq("payments/log-digger")
      expect(prepare.parent.run_id).to eq("run_1")

      subagents.started(prepared)
      expect(loop.status).to include("waiting_reason" => "waiting_subagent",
                                     "subagents" => [{ "run_id" => "run_1_s1", "agent" => "payments/log-digger",
                                                       "status" => "running" }])
      expect(loop.cost).to include("subagent_reserved_usd_micros" => 2_000_000, "remaining_usd_micros" => 2_990_000)
      wait = loop.next_step
      expect(wait.serialize).to eq("reason" => "subagent", "timeout_seconds" => 3600.0)
      expect(loop.wake?(Fleet::Workflows::Phase::WAITING_SUBAGENT)).to be(false)

      subagents.finished("run_1_s1")
      expect(loop.wake?(Fleet::Workflows::Phase::WAITING_SUBAGENT)).to be(true)
      collect = loop.next_step
      expect(collect.input.run_id).to eq("run_1_s1")
      subagents.collected("run_1_s1", collected)
      expect(loop.cost).to include("subagent_spend_usd_micros" => 400_000, "subagent_reserved_usd_micros" => 0)

      report = loop.next_step
      expect(report).to be_a(Fleet::Workflows::Commands::ReportBuiltin)
      answer = JSON.parse(report.input.content)
      expect(answer).to eq("run_id" => "run_1_s1", "agent" => "payments/log-digger", "status" => "succeeded",
                           "summary" => "found it", "actions_taken" => ["looked"], "spend_usd_micros" => 400_000)
      expect(report.input.invoke.idempotency_key).to eq("run_1:1:c")
      subagents.reported(ok_out("checked answer"))
      expect(flush(loop).map(&:content)).to eq(["checked answer"])
      expect(loop.state.subagents).to be_empty
      expect(loop.state.call_records.last.to_h).to include("status" => "finished", "result_status" => "ok")
      expect(loop.state.call_records.last.decision.action).to eq("allow") # the check's, kept past the result
      expect(loop.state.total_spend_usd_micros).to eq(410_000)
    end

    it "takes the smaller of the budget_usd asked for and the share, and spawns other teams' agents by name" do
      prepare = spawn_through_check("c", "budget_usd" => 0.25, "agent" => "ops/deployer").input
      expect(prepare.max_usd_micros).to eq(250_000)
      expect(prepare.agent.to_s).to eq("ops/deployer")
    end

    it "is answered by OpenAPPA's denial, a failed check or a failed start" do
      turn(loop, [tc("a", "spawn_subagent", { "agent" => "log-digger", "task" => "t" }),
                  tc("b", "spawn_subagent", { "agent" => "log-digger", "task" => "t" }),
                  tc("c", "spawn_subagent", { "agent" => "log-digger", "task" => "t" })])
      loop.next_step
      subagents.checked(deny_out("[appa] Blocked"))
      loop.next_step
      subagents.check_failed("sandbox gone")
      loop.next_step
      subagents.checked(allow_out)
      loop.next_step
      subagents.spawn_failed("subagent payments/log-digger has no deployed version")
      expect(flush(loop).map(&:content)).to eq(
        ["denied: [appa] Blocked", "error: the OpenAPPA check failed: sandbox gone",
         "error: the subagent did not start: subagent payments/log-digger has no deployed version"]
      )
      expect(loop.state.subagents).to be_empty
      expect(loop.state.call_records.map(&:status)).to include("denied", "failed")
    end
  end

  describe "refusals" do
    it "checks the arguments and the allowed list" do
      expect(errors_for(tc("1", "spawn_subagent", { "agent" => "stranger", "task" => "t" }),
                        tc("2", "spawn_subagent", { "agent" => "log-digger" }),
                        tc("3", "spawn_subagent", { "agent" => "log-digger", "task" => "t", "context" => "x" }),
                        tc("4", "spawn_subagent", { "agent" => "log-digger", "task" => "t", "wait" => "no" }),
                        tc("5", "spawn_subagent", { "agent" => "log-digger", "task" => "t", "budget_usd" => -1 })))
        .to eq(['error: agent "stranger" is not an allowed subagent (allowed: log-digger, ops/deployer)',
                "error: spawn_subagent needs a task", "error: context must be an object",
                "error: wait must be true or false", "error: budget_usd must be a non-negative dollar amount"])
    end

    context "when the run is a subagent at the depth limit" do
      let(:lineage) { Factories.lineage(parent_run_id: "run_0", depth: 2, spawn_binding: "b") }

      it "refuses to spawn further" do
        expect(errors_for(tc("1", "spawn_subagent", { "agent" => "log-digger", "task" => "t" })))
          .to eq(["error: this run is a subagent at depth 2 and max_depth is 2; it cannot spawn"])
      end
    end

    context "with max_concurrent 1 and max_total 2" do
      let(:spec_overrides) { { max_concurrent: 1, max_total: 2 } }

      it "refuses beyond the fan-out limits instead of queuing" do
        spawn_through_check("a", "wait" => false)
        subagents.started(prepared)
        loop.next_step
        subagents.reported(ok_out("handle"))
        expect(flush(loop).map(&:content)).to eq(["handle"])
        loop.turn_ended
        expect(errors_for(tc("b", "spawn_subagent", { "agent" => "log-digger", "task" => "t" })))
          .to eq(["error: 1 subagents are running and max_concurrent is 1; await one first"])
        loop.state.subagents_spawned = 2
        loop.state.subagents.first.status = Fleet::Workflows::Payloads::SubagentHandle::COLLECTED
        loop.turn_ended
        expect(errors_for(tc("c", "spawn_subagent", { "agent" => "log-digger", "task" => "t" })))
          .to eq(["error: 2 subagents were started and max_total is 2"])
      end
    end

    it "refuses without wallclock or budget" do
      loop.state.spend_usd_micros = 4_990_000 # the turn's model call spends the rest
      expect(errors_for(tc("1", "spawn_subagent", { "agent" => "log-digger", "task" => "t" })))
        .to eq(["error: no budget is left for a subagent: $0.000000 remains unreserved"])
      loop.turn_ended
      loop.state.spend_usd_micros = 0
      clock_time[0] = 1_000.0 + 3599.5
      expect(errors_for(tc("2", "spawn_subagent", { "agent" => "log-digger", "task" => "t" })))
        .to eq(["error: no wallclock time is left for a subagent"])
    end
  end

  describe "spawn_subagent without wait and await_subagents" do
    it "returns a handle, then awaits every open child and answers with all of them" do
      args = { "agent" => "log-digger", "task" => "dig", "wait" => false }
      turn(loop, [tc("a", "spawn_subagent", args), tc("b", "spawn_subagent", args)])
      loop.next_step
      subagents.checked(allow_out)
      loop.next_step
      subagents.started(prepared("run_1_s1"))
      handle = loop.next_step
      expect(JSON.parse(handle.input.content)).to include("run_id" => "run_1_s1", "status" => "running",
                                                          "max_usd_micros" => 2_000_000)
      subagents.reported(ok_out(handle.input.content))
      loop.next_step # the second call of the turn
      subagents.checked(allow_out)
      expect(loop.next_step.input.child_run_id).to eq("run_1_s2")
      subagents.started(prepared("run_1_s2"))
      loop.next_step
      subagents.reported(ok_out("h2"))
      flush(loop)
      loop.turn_ended

      turn(loop, [tc("w", "await_subagents")])
      loop.next_step
      subagents.checked(allow_out)
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::Wait)
      subagents.finished("run_1_s1")
      expect(loop.wake?(Fleet::Workflows::Phase::WAITING_SUBAGENT)).to be(false)
      subagents.finished("run_1_s2", error: "child workflow failed")
      subagents.finished("run_1_s2") # a second report changes nothing
      subagents.finished("run_unknown")
      loop.next_step
      subagents.collected("run_1_s1", collected(summary: "x" * 9_000))
      loop.next_step
      subagents.collect_failed("run_1_s2", "registry down")
      answers = JSON.parse(loop.next_step.input.content)
      expect(answers.size).to eq(2)
      expect(answers[0]["summary"]).to eq("#{'x' * 8_192} [truncated]")
      expect(answers[1]).to include("status" => "unknown", "error" => "child workflow failed",
                                    "summary" => "the subagent's record could not be read: registry down",
                                    "spend_usd_micros" => 2_000_000)
      subagents.reported(deny_out("[appa] withheld"))
      expect(flush(loop).map(&:content)).to eq(["denied: [appa] withheld"])
      expect(loop.state.subagents).to be_empty
    end

    it "awaits named children and refuses unknown ones" do
      expect(errors_for(tc("1", "await_subagents"), tc("2", "await_subagents", { "run_ids" => "run_1_s1" }),
                        tc("3", "await_subagents", { "run_ids" => ["run_x"] })))
        .to eq(["error: no subagents to await", "error: run_ids must be a list of subagent run ids",
                "error: no subagent to await with run id run_x"])
      loop.turn_ended
      spawn_through_check("a", "wait" => false)
      subagents.started(prepared)
      loop.next_step
      subagents.report_failed("sandbox gone")
      expect(flush(loop).map(&:content)).to eq(["error: the OpenAPPA check of the answer failed: sandbox gone"])
      loop.turn_ended
      turn(loop, [tc("w", "await_subagents", { "run_ids" => %w[run_1_s1 run_1_s1] })])
      loop.next_step
      subagents.checked(allow_out)
      expect(loop.state.awaiting).to eq(["run_1_s1"])
    end
  end

  describe "taint across a spawn" do
    let(:input) do
      taint = Fleet::Contracts::TaintSpec.new(trust_chain: %w[suspicious trusted])
      Factories.run_input(plan: loop_plan(subagents: subagent_spec, taint: taint))
    end

    # Spawns with wait, then settles the child with the given taint and reports its answer.
    define_method(:delegate) do |id, trust:, sources:|
      prepare = spawn_through_check(id).input
      subagents.started(prepared("run_1_s#{loop.state.subagent_seq}"))
      loop.next_step
      subagents.finished(prepare.child_run_id)
      loop.next_step
      subagents.collected(prepare.child_run_id, collected(trust: trust, tainted_by: sources))
      loop.next_step
      subagents.reported(ok_out("answer"))
      flush(loop)
      loop.turn_ended
      prepare
    end

    it "starts a child with the parent's taint and takes the child's back with its answer" do
      first = delegate("a", trust: "suspicious", sources: ["turn 1: web__fetch {}"])
      expect([first.trust, first.tainted_by]).to eq([nil, []])
      expect([loop.state.trust, loop.state.tainted_by])
        .to eq(["suspicious", ["subagent run_1_s1: turn 1: web__fetch {}"]])
      # A later child starts tainted, and an untainted answer does not raise the parent again.
      expect(delegate("b", trust: nil, sources: []).to_h)
        .to include("trust" => "suspicious", "tainted_by" => ["subagent run_1_s1: turn 1: web__fetch {}"])
      expect(loop.state.trust).to eq("suspicious")
    end

    it "has a child run start at its inherited taint and end with it in its outcome" do
      child = Factories.run_input(plan: loop_plan, lineage: Factories.lineage(parent_run_id: "run_0", depth: 1,
                                                                              spawn_binding: "run_0:1:c"),
                                  trust: "suspicious", tainted_by: ["turn 1: web__fetch {}"])
      run = Fleet::Workflows::AgentLoop.new(child, clock: clock)
      boot(run)
      turn(run, [], text: "done")
      expect(finish_run(run).outcome.to_h).to include("trust" => "suspicious",
                                                      "tainted_by" => ["turn 1: web__fetch {}"])
    end
  end

  describe "stopping children" do
    it "passes a cancel on, then escalates to Temporal cancellation, then abandons the child" do
      spawn_through_check("c")
      subagents.started(prepared)
      loop.next_step
      loop.request_cancel
      expect(loop.wake?(Fleet::Workflows::Phase::WAITING_SUBAGENT)).to be(true)
      graceful = loop.next_step
      expect(graceful.serialize).to eq("run_ids" => ["run_1_s1"], "hard" => false)
      expect(loop.wake?(Fleet::Workflows::Phase::WAITING_SUBAGENT)).to be(false)
      expect(loop.next_step.serialize).to eq("reason" => "subagent", "timeout_seconds" => 120.0)
      clock_time[0] += 30
      expect(loop.next_step.timeout_seconds).to eq(90.0)
      clock_time[0] += 90
      expect(loop.next_step.serialize).to eq("run_ids" => ["run_1_s1"], "hard" => true)
      clock_time[0] += 120
      collect = loop.next_step
      expect(collect).to be_a(Fleet::Workflows::Commands::CollectSubagent)
      expect(loop.state.subagents.first.error).to eq("did not stop within 120s of its cancellation; left to the reaper")
      subagents.collected("run_1_s1", collected(status: "running", summary: "subagent ended running"))
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::ReportBuiltin)
    end

    it "stops children at the deadline" do
      spawn_through_check("c")
      subagents.started(prepared)
      clock_time[0] += 3600
      expect(loop.next_step.serialize).to eq("run_ids" => ["run_1_s1"], "hard" => false)
    end

    it "drains live children before the run finishes and counts their spend" do
      spawn_through_check("c", "wait" => false)
      subagents.started(prepared)
      loop.next_step
      subagents.reported(ok_out("handle"))
      flush(loop)
      loop.turn_ended
      expect(loop.wake?(Fleet::Workflows::Phase::FINISH)).to be(false)
      turn(loop, [], text: "done", cost: 0)
      expect(loop.next_step.serialize).to eq("run_ids" => ["run_1_s1"], "hard" => false)
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::Wait)
      subagents.finished("run_1_s1")
      expect(loop.wake?(Fleet::Workflows::Phase::FINISH)).to be(true)
      loop.next_step
      subagents.collected("run_1_s1", collected(status: "canceled"))
      finish = finish_run(loop)
      expect(finish.outcome.spend_usd_micros).to eq(410_000)
      expect(finish.update.changes["spend_usd_micros"]).to eq(410_000)
      expect(finish.notify).not_to be_nil
    end

    it "keeps the run from continuing as new while a child is live" do
      spawn_through_check("c", "wait" => false)
      subagents.started(prepared)
      loop.history_observed(events: 0, suggested: true)
      loop.next_step
      subagents.reported(ok_out("handle"))
      flush(loop)
      loop.turn_ended
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::CallLlm)
    end
  end

  context "when the run is a quiet subagent" do
    let(:quiet) { true }
    let(:lineage) { Factories.lineage(parent_run_id: "run_0", depth: 1, spawn_binding: "run_0:1:c") }

    it "keeps its progress in the transcript and posts no final message" do
      expect(errors_for(tc("1", "post_message", { "text" => "hi" }), tc("2", "post_message")))
        .to eq([Fleet::Workflows::Builtins::QUIET_NOTE, "error: post_message needs text"])
      loop.turn_ended
      turn(loop, [], text: "done")
      expect(finish_run(loop).notify).to be_nil
    end
  end

  it "has a subagent run without its parent's spawn binding refuse to start" do
    unbound = Factories.run_input(plan: loop_plan, lineage: Factories.lineage(parent_run_id: "run_0", depth: 1))
    finish = Fleet::Workflows::AgentLoop.new(unbound).next_step
    expect(finish).to be_a(Fleet::Workflows::Commands::Finish)
    expect(finish.outcome.to_h).to include("status" => "failed",
                                           "summary" => "refused: a subagent run must carry its parent's spawn binding")
  end
end
# rubocop:enable RSpec/ExampleLength

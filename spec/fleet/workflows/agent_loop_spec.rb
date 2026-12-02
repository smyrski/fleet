# typed: false
# frozen_string_literal: true

# Scenario walks through the state machine are long by nature.
# rubocop:disable RSpec/ExampleLength

require "fleet/workflows"
require_relative "../../support/loop_helpers"

RSpec.describe Fleet::Workflows::AgentLoop do
  include LoopHelpers

  let(:clock_time) { [1_000.0] }
  let(:clock) { -> { clock_time[0] } }
  let(:budget_overrides) { {} }
  let(:input) { Factories.run_input(plan: loop_plan(budget: budget_overrides)) }
  let(:loop) { described_class.new(input, clock: clock) }

  describe "the happy path" do
    it "starts the sandbox, initialises the transcript, calls tools and finishes" do
      start = loop.next_step
      expect(start.input.task_queue).to eq("sandbox-run_1")
      expect(start.input.wallclock_seconds).to eq(3600)
      boot(loop)
      if loop.state.phase == Fleet::Workflows::Phase::TRANSCRIPT
        expect(loop.next_step.input.system_prompt).to eq("You are a triage assistant.")
      end

      call_cmd = turn(loop, [tc("t1", "loki__query", { "q" => "x" })])
      expect(call_cmd.input.turn).to eq(1)
      expect(call_cmd.input.tools.size).to eq(loop_tools.size)
      expect(call_cmd.input.budget_remaining_usd_micros).to eq(5_000_000)
      expect(call_cmd.input.no_tools_final_turn).to be(false)

      invoke = loop.next_step
      expect(invoke).to be_a(Fleet::Workflows::Commands::InvokeTool)
      expect(invoke.input.call.arguments).to eq({ "q" => "x", "tenant" => "payments" })
      expect(invoke.input.idempotency_key).to eq("run_1:1:t1")
      expect(invoke.input.approved).to be(false)
      expect(loop.next_step.input.to_h).to eq(invoke.input.to_h)
      loop.tool_completed(tool_out(content: "42", content_ref: "blob:1"))

      append = loop.next_step
      expect(append).to be_a(Fleet::Workflows::Commands::AppendTranscript)
      loop.appended
      # The sandbox ran a call this turn, so OpenAPPA hears the turn ended before the next one.
      expect(loop.status["phase"]).to eq("turn_end")
      expect(end_turn(loop).input.to_h).to eq("run_id" => "run_1", "turn" => 1)
      expect(loop.state.turn_end_due).to be(false)
      entries = append.input.entries
      expect(entries.map(&:to_h)).to eq([{ "id" => "run_1:1:t1:result", "role" => "tool", "content" => "42",
                                           "tool_call_id" => "t1", "content_ref" => "blob:1", "tool_calls" => [] }])
      expect(loop.state.actions_taken).to eq([])
      expect(loop.status).to include("phase" => "turn", "turn" => 1, "tool_calls" => 1, "spend_usd_micros" => 10_000,
                                     "sandbox_id" => "sb", "waiting_reason" => nil)

      turn(loop, [tc("t2", "finish", { "status" => "failed", "summary" => "could not", "actions_taken" => ["a"] })])
      fin = finish_run(loop)
      expect(fin.outcome.to_h).to include("status" => "failed", "summary" => "could not", "actions_taken" => ["a"],
                                          "turns" => 2, "tool_calls" => 2, "spend_usd_micros" => 20_000)
      expect(fin.update.changes).to include("status" => "failed", "turns" => 2)
      expect(fin.notify).to be_nil
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::StopSandbox)
      expect(loop.next_step.input.sandbox_id).to eq("sb")
      loop.sandbox_stopped
      expect(loop).to be_done
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::Done)
      expect(loop.cost).to include("spend_usd_micros" => 20_000, "cap_usd_micros" => 5_000_000,
                                   "remaining_usd_micros" => 4_980_000, "turns" => 2,
                                   "max_turns" => 20, "model" => "anthropic/claude-sonnet-5-5")
    end

    it "treats a plain answer as a successful finish and skips the sandbox stop without a sandbox" do
      expect(loop.outcome.summary).to eq("no outcome recorded")
      expect(loop.status).to include("sandbox_id" => nil, "phase" => "init")
      loop.sandbox_failed("no capacity")
      fin = finish_run(loop)
      expect(fin.outcome.status).to eq("failed")
      expect(fin.outcome.summary).to include("no capacity")
      expect(loop).to be_done

      other = described_class.new(input, clock: clock)
      boot(other)
      turn(other, [], text: "All good.")
      expect(other.next_step.outcome.to_h).to include("status" => "succeeded", "summary" => "All good.")
    end

    it "fails the run when the model activity fails and notifies when a channel exists" do
      slack_thread = Fleet::Contracts::Conversation.new(type: "slack_thread")
      conversational = Factories.run_input(plan: loop_plan,
                                           trigger: Factories.trigger_event(conversation: slack_thread))
      l = described_class.new(conversational, clock: clock)
      boot(l)
      l.next_step
      l.llm_failed("boom")
      fin = finish_run(l)
      expect(fin.outcome.summary).to eq("model call failed: boom")
      expect(fin.notify.kind).to eq("final")
      expect(fin.notify.idempotency_key).to eq("run_1:notify:final")
    end

    it "notifies on an output channel without a conversation" do
      l = described_class.new(Factories.run_input(plan: Factories.run_plan(output_channel: "#ops")), clock: clock)
      boot(l)
      turn(l, [], text: "ok")
      expect(l.next_step.notify.channel).to eq("#ops")
    end
  end

  describe "tool results" do
    before { boot(loop) }

    it "records write actions, prefixes non-ok statuses and surfaces unknown outcomes" do
      turn(loop, [tc("a", "k8s__restart", { "d" => "x" }), tc("b", "loki__query"), tc("c", "loki__query", { "z" => 1 }),
                  tc("d", "nope"), tc("e", "loki__query", { "f" => 1 })])
      loop.tool_completed(tool_out(content: "restarted"))
      loop.tool_completed(tool_out(status: "timeout", content: "slow"))
      loop.tool_completed(tool_out(status: "unknown_outcome", content: "interrupted"))
      loop.tool_failed("activity timed out")
      contents = flush(loop).map(&:content)
      expect(contents[0]).to eq("restarted")
      expect(contents[1]).to eq("timeout: slow")
      expect(contents[2]).to start_with("UNKNOWN_OUTCOME: interrupted\n")
      expect(contents[2]).to include("Do not retry")
      expect(contents[3]).to eq('error: unknown tool "nope"')
      expect(contents[4]).to eq("error: tool activity failed: activity timed out")
      expect(loop.state.actions_taken).to eq(['k8s__restart({"d":"x"})'])
    end

    it "accepts finish even when it is not in the plan and defaults the status" do
      bare = described_class.new(Factories.run_input, clock: clock)
      boot(bare)
      turn(bare, [tc("f", "finish", { "status" => "weird", "summary" => "s", "actions_taken" => "x" })])
      expect(bare.next_step.outcome.to_h).to include("status" => "succeeded", "summary" => "s", "actions_taken" => [])
    end
  end

  describe "builtins" do
    before { boot(loop) }

    it "validates arguments and reports subagents as unavailable when disabled" do
      turn(loop, [tc("1", "ask_human"), tc("2", "post_message"), tc("3", "load_skill", { "name" => "x" }),
                  tc("4", "read_more"), tc("5", "remember", {}), tc("6", "recall"), tc("7", "spawn_subagent"),
                  tc("8", "weird")])
      contents = flush(loop).map(&:content)
      expect(contents).to eq([
                               "error: ask_human needs a question", "error: post_message needs text",
                               'error: unknown skill "x"; available: runbook', "error: read_more needs a ref",
                               "error: remember needs a key", "error: recall needs a key",
                               "error: subagents are not enabled for this agent", 'error: unknown builtin "weird"'
                             ])
    end

    it "maps builtins to their activities" do
      turn(loop, [tc("1", "post_message", { "text" => "hi" }), tc("2", "load_skill", { "name" => "runbook" }),
                  tc("3", "read_more", { "ref" => "blob:1", "offset" => 100 }),
                  tc("4", "read_more", { "ref" => "blob:2" }),
                  tc("5", "remember", { "key" => "k", "value" => "v" }), tc("6", "recall", { "key" => "k" })])
      notify = loop.next_step
      expect(notify).to be_a(Fleet::Workflows::Commands::Notify)
      expect(notify.input.to_h).to include("kind" => "message", "text" => "hi",
                                           "idempotency_key" => "run_1:notify:1:1")
      loop.builtin_completed("posted")
      skill = loop.next_step
      expect(skill).to be_a(Fleet::Workflows::Commands::LoadSkill)
      expect(skill.input.skill.path).to eq("skills/runbook.md")
      expect(skill.input.bundle_uri).to eq("file:///tmp/bundle.tar")
      loop.builtin_failed("skill file missing")
      more = loop.next_step
      expect(more).to be_a(Fleet::Workflows::Commands::ReadMore)
      expect(more.input.to_h).to include("ref" => "blob:1", "offset" => 100)
      loop.builtin_completed("page")
      expect(loop.next_step.input.offset).to eq(0)
      loop.builtin_completed("page0")
      mem = loop.next_step
      expect(mem).to be_a(Fleet::Workflows::Commands::Memory)
      expect(mem.input.to_h).to include("op" => "set", "key" => "k", "value" => "v")
      loop.builtin_completed("stored")
      get = loop.next_step.input
      expect(get.to_h).to include("op" => "get", "key" => "k")
      expect(get.value).to be_nil
      loop.builtin_completed("v")
      expect(flush(loop).map(&:content)).to eq(["posted", "error: skill file missing", "page", "page0", "stored", "v"])
    end

    it "validates findings, records them, and fills an investigation write-up from the latest" do
      writeup = Factories.tool_schema(name: "notion__create_writeup", server: "notion", risk: "write",
                                      pinned_arguments: { "template" => "investigation" })
      plan = loop_plan.to_h.merge("tools" => (loop_tools + [writeup]).map(&:to_h))
      run = described_class.new(Factories.run_input(plan: Fleet::Contracts::RunPlan.from_hash(plan)), clock: clock)
      boot(run)
      report = { "summary" => "dns", "status" => "root_cause_identified",
                 "root_cause" => { "statement" => "resolver", "confidence" => 90 } }
      turn(run, [tc("bad", "report_findings", { "status" => "nope" }), tc("f1", "report_findings", report)])
      record = run.next_step
      expect(record).to be_a(Fleet::Workflows::Commands::RecordFindings)
      expect(record.input.to_h).to include("run_id" => "run_1", "turn" => 1, "tool_call_id" => "f1",
                                           "idempotency_key" => "run_1:1:f1")
      expect(record.input.findings).to include("summary" => "dns", "hypotheses" => [])
      run.builtin_completed("Findings recorded (version 1).")
      contents = flush(run).map(&:content)
      expect(contents.first).to start_with("error: findings not recorded: summary is required; status must be")
      expect(contents.last).to eq("Findings recorded (version 1).")
      expect(run.state.findings["root_cause"]["statement"]).to eq("resolver")

      turn(run, [tc("w", "notion__create_writeup", { "fields" => { "title" => "t", "summary" => "mine" } })])
      fields = run.next_step.input.call.arguments["fields"]
      expect(fields).to include("title" => "t", "summary" => "mine",
                                "root_cause" => "resolver (confidence 90%)")
    end

    it "asks a human and resumes on the reply" do
      turn(loop, [tc("q", "ask_human", { "question" => "Proceed?" })])
      ask = loop.next_step
      expect(ask).to be_a(Fleet::Workflows::Commands::WaitHuman)
      expect(ask.question).to eq("Proceed?")
      expect(ask.notify.kind).to eq("question")
      loop.human_asked
      wait = loop.next_step
      expect(wait).to be_a(Fleet::Workflows::Commands::Wait)
      expect(wait.reason).to eq("human")
      expect(wait.timeout_seconds).to eq(3600.0)
      expect(loop).to be_waiting
      expect(loop.status).to include("waiting_reason" => "waiting_human")
      expect(loop.wake?(Fleet::Workflows::Phase::WAITING_HUMAN)).to be(false)
      loop.human_message(Fleet::Contracts::HumanMessage.new(from: "alice", text: "yes", at: "t"))
      expect(loop.wake?(Fleet::Workflows::Phase::WAITING_HUMAN)).to be(true)
      loop.wait_finished(timed_out: false)
      expect(flush(loop).map(&:content)).to eq(["alice: yes"])
    end

    it "aborts the human wait on deadline or cancel" do
      turn(loop, [tc("q", "ask_human", { "question" => "Proceed?" })])
      loop.next_step
      loop.human_asked
      loop.wait_finished(timed_out: false)
      expect(loop.state.phase).to eq(Fleet::Workflows::Phase::WAITING_HUMAN)
      loop.wait_finished(timed_out: true)
      expect(flush(loop).map(&:content)).to eq(["error: no human reply before the wallclock deadline"])

      turn(loop, [tc("q2", "ask_human", { "question" => "Again?" })])
      loop.next_step
      loop.human_asked
      loop.request_cancel
      loop.wait_finished(timed_out: false)
      expect(flush(loop).map(&:content)).to eq(["error: run cancel requested while waiting for a human reply"])
    end

    it "queues unsolicited human messages and trigger updates for the next turn" do
      loop.human_message(Fleet::Contracts::HumanMessage.new(from: "bob", text: "fyi", at: "t"))
      loop.trigger_update({ "status" => "resolved" })
      entries = flush(loop)
      expect(entries.map(&:to_h)).to eq([
                                          { "id" => "run_1:msg:1", "role" => "user", "content" => "bob: fyi",
                                            "tool_calls" => [] },
                                          { "id" => "run_1:msg:2", "role" => "user",
                                            "content" => "Trigger update:\n{\"status\":\"resolved\"}",
                                            "tool_calls" => [] }
                                        ])
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::CallLlm)
    end

    it "calls out a resolved alert so the agent can wrap up early" do
      loop.trigger_update({ "alert" => { "status" => "resolved" } })
      expect(flush(loop).map(&:content)).to eq([
                                                 "The triggering alert has resolved. Finish once nothing is left " \
                                                 "to report.\nTrigger update:\n{\"alert\":{\"status\":\"resolved\"}}"
                                               ])
    end
  end

  describe "policy and approvals" do
    before { boot(loop) }

    it "denies shell commands that are not allowlisted" do
      turn(loop, [tc("s", "shell", { "command" => "rm -rf /" })])
      expect(flush(loop).first.content).to start_with("denied: command")
    end

    it "requests, audits and executes an approved call" do
      # The request names the credential the call runs with: its server's binding.
      delete = Factories.tool_schema(name: "k8s__delete", risk: "destructive", server: "k8s")
      plan_with_cred = Factories.run_plan(
        tools: loop_tools.map { |t| t.name == "k8s__delete" ? delete : t },
        mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "k8s", transport: "streamable",
                                                          credentials: ["k8s-rb"])],
        credentials: [Fleet::Contracts::CredentialSpec.new(name: "k8s-rb", engine: "kubernetes",
                                                           require_approval: true)],
        approvals: Fleet::Contracts::ApprovalSpec.new(approvers: ["@oncall"], channel: "#approvals",
                                                      timeout_seconds: 60)
      )
      l = described_class.new(Factories.run_input(plan: plan_with_cred), clock: clock)
      boot(l)
      turn(l, [tc("d", "k8s__delete", { "pod" => "x", "reason" => "stuck" })])
      req = l.next_step
      expect(req).to be_a(Fleet::Workflows::Commands::RequestApproval)
      expect(req.input.risk).to eq("destructive")
      expect(req.input.request.to_h).to include("id" => "run_1:1:d", "credential" => "k8s-rb",
                                                "approvers" => ["@oncall"],
                                                "channel" => "#approvals", "expires_at" => "1970-01-01T00:17:40Z")
      expect(req.input.request.reason).to include("model reason: stuck")
      l.approval_requested
      wait = l.next_step
      expect(wait.reason).to eq("approval")
      expect(wait.timeout_seconds).to eq(60.0)
      expect(l.status).to include("pending_approval_id" => "run_1:1:d", "waiting_reason" => "waiting_approval")

      l.approval_decided(Fleet::Contracts::ApprovalDecision.new(request_id: "other", approved: true, approver: "x"))
      expect(l.state.phase).to eq(Fleet::Workflows::Phase::WAITING_APPROVAL)
      l.approval_decided(Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:1:d", approved: true,
                                                                approver: "alice"))
      l.wait_finished(timed_out: false)
      audit = l.next_step
      expect(audit).to be_a(Fleet::Workflows::Commands::RecordAudit)
      expect(audit.input.to_h).to include("kind" => "approval_decided", "actor" => "alice")
      expect(audit.input.detail).to include("approved" => true, "request_id" => "run_1:1:d")
      l.audited
      invoke = l.next_step
      expect(invoke).to be_a(Fleet::Workflows::Commands::InvokeTool)
      expect(invoke.input.approved).to be(true)
      expect(invoke.input.approval_id).to eq("run_1:1:d")
      l.tool_completed(tool_out(content: "deleted"))
      expect(l.state.approved).to be(false)
      expect(flush(l).first.content).to eq("deleted")
    end

    it "returns a denial with the approver's note as the tool result" do
      turn(loop, [tc("d", "k8s__delete", { "pod" => "x" })])
      req = loop.next_step
      expect(req.input.request.reason).to include("model reason: Query logs")
      expect(req.input.request.channel).to be_nil
      loop.approval_requested
      loop.approval_decided(Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:1:d", approved: false,
                                                                   approver: "bob",
                                                                   note: "no"))
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::RecordAudit)
      loop.audited
      expect(flush(loop).first.content).to eq("denied: approval denied by bob (no)")
    end

    it "applies the timeout policy" do
      turn(loop, [tc("d", "k8s__delete", { "pod" => "x" })])
      loop.next_step
      loop.approval_requested
      loop.wait_finished(timed_out: true)
      loop.audited
      expect(flush(loop).first.content).to eq("denied: approval timed out after 1800s")

      approving = Factories.run_plan(tools: loop_tools,
                                     approvals: Fleet::Contracts::ApprovalSpec.new(on_timeout: "approve"))
      l = described_class.new(Factories.run_input(plan: approving), clock: clock)
      boot(l)
      turn(l, [tc("d", "k8s__delete", { "pod" => "x" })])
      l.next_step
      l.approval_requested
      l.wait_finished(timed_out: true)
      expect(l.next_step.input.actor).to eq("timeout")
      l.audited
      expect(l.next_step.input.approved).to be(true)
    end

    it "aborts an approval wait on cancel and summarises" do
      turn(loop, [tc("d", "k8s__delete", { "pod" => "x" })])
      loop.next_step
      loop.approval_requested
      loop.wait_finished(timed_out: false)
      expect(loop.state.phase).to eq(Fleet::Workflows::Phase::WAITING_APPROVAL)
      loop.request_cancel
      expect(loop.wake?(Fleet::Workflows::Phase::WAITING_APPROVAL)).to be(true)
      loop.wait_finished(timed_out: false)
      expect(flush(loop).first.content).to eq("error: run cancel requested while waiting for approval")
      final = loop.next_step
      # The tools stay in the request (the cached prefix); the brain forbids calls instead.
      expect(final.input.tools).to eq(input.plan.tools)
      expect(final.input.no_tools_final_turn).to be(true)
      loop.llm_completed(llm_out([tc("ignored", "loki__query")], text: "Summary."))
      expect(loop.next_step.outcome.to_h).to include("status" => "canceled", "summary" => "Summary.")
    end
  end

  describe "guardrails" do
    before { boot(loop) }

    it "halts on three identical calls" do
      3.times do |i|
        turn(loop, [tc("c#{i}", "loki__query", { "q" => "same" })])
        next unless i < 2

        loop.tool_completed(tool_out)
        flush(loop)
      end
      outcome = loop.next_step.outcome
      expect(outcome.status).to eq("failed")
      expect(outcome.summary).to include("3 times in a row")
    end

    it "keeps only a bounded window of fingerprints" do
      calls = (1..9).map { |i| tc("c#{i}", "loki__query", { "i" => i }) }
      turn(loop, calls)
      9.times { loop.tool_completed(tool_out) }
      expect(loop.state.recent_calls.size).to eq(8)
      expect(loop.state.recent_calls.first).to include('"i":2')
    end

    it "halts on a repeated cycle" do
      turn(loop, [tc("1", "loki__query", { "a" => 1 }), tc("2", "loki__query", { "b" => 1 })])
      loop.tool_completed(tool_out)
      loop.tool_completed(tool_out)
      flush(loop)
      turn(loop, [tc("3", "loki__query", { "a" => 1 }), tc("4", "loki__query", { "b" => 1 })])
      loop.tool_completed(tool_out)
      expect(loop.next_step.outcome.summary).to include("cycle of 2")
    end

    context "with a tool-call cap" do
      let(:budget_overrides) { { max_tool_calls: 1 } }

      it "refuses further calls and summarises" do
        turn(loop, [tc("1", "loki__query"), tc("2", "loki__query", { "x" => 1 })])
        loop.tool_completed(tool_out)
        expect(flush(loop).last.content).to include("tool call budget exhausted (max_tool_calls=1)")
        final = loop.next_step
        expect(final).to be_a(Fleet::Workflows::Commands::CallLlm)
        expect(final.input.no_tools_final_turn).to be(true)
        loop.llm_completed(llm_out([], text: "Out of calls."))
        expect(loop.next_step.outcome.to_h).to include("status" => "budget_exhausted", "summary" => "Out of calls.")
      end
    end

    context "with on_exhausted stop" do
      let(:budget_overrides) { { max_turns: 1, on_exhausted: "stop" } }

      it "stops immediately" do
        turn(loop, [tc("1", "loki__query")])
        loop.tool_completed(tool_out)
        flush(loop)
        expect(loop.next_step.outcome.to_h).to include("status" => "budget_exhausted",
                                                       "summary" => "budget exhausted (max_turns)")
      end
    end

    context "with on_exhausted downgrade_model" do
      let(:budget_overrides) { { max_usd_micros: 1_000_000, on_exhausted: "downgrade_model" } }

      it "switches to the cheap alias once and stops at the secondary cap" do
        turn(loop, [tc("1", "loki__query")], cost: 1_000_000)
        loop.tool_completed(tool_out)
        flush(loop)
        cheap = loop.next_step
        expect(cheap.input.model.primary).to eq("default-cheap")
        expect(cheap.input.budget_remaining_usd_micros).to eq(250_000)
        expect(loop.cost).to include("cap_usd_micros" => 1_250_000, "model" => "default-cheap")
        loop.llm_completed(llm_out([tc("2", "loki__query")], cost: 300_000))
        loop.tool_completed(tool_out)
        flush(loop)
        expect(loop.next_step.outcome.summary).to eq("budget exhausted (max_usd)")
      end

      it "stops when no cheap alias is configured" do
        l = described_class.new(input, options: described_class::Options.new(cheap_alias: nil), clock: clock)
        boot(l)
        turn(l, [], text: "x", cost: 1_000_000)
        expect(l.next_step.outcome.status).to eq("succeeded")
        m = described_class.new(input, options: described_class::Options.new(cheap_alias: nil), clock: clock)
        boot(m)
        turn(m, [tc("1", "loki__query")], cost: 1_000_000)
        m.tool_completed(tool_out)
        flush(m)
        expect(m.next_step.outcome.summary).to eq("budget exhausted (max_usd)")
      end

      it "stops on turn exhaustion even with a cheap alias" do
        l = described_class.new(Factories.run_input(plan: Factories.run_plan(
          tools: loop_tools, budget: Factories.budget(max_turns: 1, on_exhausted: "downgrade_model")
        )), clock: clock)
        boot(l)
        turn(l, [tc("1", "loki__query")])
        l.tool_completed(tool_out)
        flush(l)
        expect(l.next_step.outcome.summary).to eq("budget exhausted (max_turns)")
      end
    end

    it "takes a final turn when the wallclock deadline passes" do
      turn(loop, [tc("1", "loki__query")])
      loop.tool_completed(tool_out)
      flush(loop)
      clock_time[0] = 5_000.0
      final = loop.next_step
      expect(final.input.no_tools_final_turn).to be(true)
      loop.llm_completed(llm_out([], text: "Out of time."))
      expect(loop.next_step.outcome.to_h).to include("status" => "budget_exhausted", "summary" => "Out of time.")
    end
  end

  describe "pause, cancel and continue-as-new" do
    before { boot(loop) }

    it "waits while paused and resumes" do
      loop.pause
      wait = loop.next_step
      expect(wait).to be_a(Fleet::Workflows::Commands::Wait)
      expect(wait.reason).to eq("paused")
      expect(loop).to be_waiting
      expect(loop.status).to include("waiting_reason" => "paused", "paused" => true)
      expect(loop.wake?(Fleet::Workflows::Phase::TURN)).to be(false)
      loop.wait_finished(timed_out: false)
      expect(loop.state.paused).to be(true)
      loop.resume
      expect(loop.wake?(Fleet::Workflows::Phase::TURN)).to be(true)
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::CallLlm)
    end

    it "lets the deadline override a pause" do
      loop.pause
      loop.next_step
      loop.wait_finished(timed_out: true)
      expect(loop.state.paused).to be(false)
    end

    it "lets cancel override a pause" do
      loop.pause
      loop.request_cancel
      expect(loop.next_step.input.no_tools_final_turn).to be(true)
    end

    it "ignores wait_finished in non-waiting phases" do
      turn(loop, [tc("d", "k8s__delete")])
      loop.next_step
      loop.approval_requested
      loop.approval_decided(Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:1:d", approved: false,
                                                                   approver: "b"))
      loop.wait_finished(timed_out: false)
      expect(loop.state.phase).to eq(Fleet::Workflows::Phase::AUDIT)
    end

    it "resumes a pending final turn from carried state" do
      carried = Fleet::Workflows::State.new(phase: Fleet::Workflows::Phase::TURN, final_turn: "cancel",
                                            deadline_at: 9_000.0, turn: 3)
      resumed = described_class.new(input, state: carried, clock: clock)
      cmd = resumed.next_step
      expect(cmd).to be_a(Fleet::Workflows::Commands::CallLlm)
      expect(cmd.input.no_tools_final_turn).to be(true)
      expect(cmd.input.turn).to eq(4)
    end

    it "suggests continue-as-new on the configured cadence and carries small state" do
      l = described_class.new(input, options: described_class::Options.new(continue_every: 2), clock: clock)
      boot(l)
      2.times do |i|
        turn(l, [tc("c#{i}", "loki__query", { "i" => i })])
        l.tool_completed(tool_out)
        flush(l)
      end
      can = l.next_step
      expect(can).to be_a(Fleet::Workflows::Commands::ContinueAsNew)
      expect(can.state.continued_at_turn).to eq(2)
      expect(can.state.to_h).to include("turn" => 2, "phase" => "turn")
      expect(l.next_step).to be_a(Fleet::Workflows::Commands::ContinueAsNew)

      carried = Fleet::Workflows::State.from_hash(JSON.parse(JSON.generate(can.state.to_h)))
      resumed = described_class.new(input, state: carried, options: described_class::Options.new(continue_every: 2),
                                           clock: clock)
      expect(resumed.next_step).to be_a(Fleet::Workflows::Commands::CallLlm)
      expect(resumed.next_step.input.turn).to eq(3)
    end
  end

  describe "context compaction" do
    let(:options) do
      described_class::Options.new(context_window: 1_000, output_reserve_tokens: 200, compact_threshold_percent: 50,
                                   compact_keep_turns: 2, compact_min_turn_gap: 3)
    end
    let(:loop) { described_class.new(input, options: options, clock: clock) }

    # Token counts as input:, cached:, creation:, output: (each defaults to 0).
    define_method(:usage_out) do |calls, window: nil, **tokens|
      usage = Fleet::Contracts::Usage.new(input_tokens: tokens.fetch(:input, 0),
                                          cached_tokens: tokens.fetch(:cached, 0),
                                          cache_creation_tokens: tokens.fetch(:creation, 0),
                                          output_tokens: tokens.fetch(:output, 0))
      Fleet::Contracts::LlmCompleteOutput.new(message_id: "m", text: "t", tool_calls: calls, model_used: "m",
                                              provider: "p", cost_usd_micros: 10_000, context_window: window,
                                              usage: usage)
    end

    define_method(:tool_turn) do |l, _id, output|
      expect(l.next_step).to be_a(Fleet::Workflows::Commands::CallLlm)
      l.llm_completed(output)
      l.tool_completed(tool_out(content: "x" * 40))
      flush(l)
    end

    it "estimates the first epoch from the plan and grows it from replies and tool results" do
      boot(loop)
      system = Fleet::Workflows::TokenEstimate.text("You are a triage assistant.")
      tools = Fleet::Workflows::TokenEstimate.tools(loop_tools)
      trigger = Fleet::Workflows::TokenEstimate.text('{"text":"hello"}')
      expect(loop.state.context_tokens).to eq(system + tools + trigger)
      expect(loop.cost).to include("context_tokens" => system + tools + trigger, "context_budget" => 400, "epoch" => 0)
      start = loop.state.context_tokens
      tool_turn(loop, "a", usage_out([tc("a", "loki__query", { "q" => "x" })]))
      # reply: text "t" (1) + the call json; result: 40 chars => 10
      call_json = Fleet::Workflows::TokenEstimate.calls([tc("a", "loki__query", { "q" => "x" })])
      expect(loop.state.context_tokens).to eq(start + 1 + call_json + 10)
      expect(loop.status).to include("context_tokens" => start + 1 + call_json + 10, "epoch" => 0)
    end

    it "trusts the provider's usage, compacts over budget, audits and continues as new" do
      boot(loop)
      # The run's taint (ADR-0012) is workflow state, not transcript: compaction keeps it.
      loop.state.trust = "suspicious"
      loop.state.tainted_by = ["trigger: api event evt_1"]
      tool_turn(loop, "a", usage_out([tc("a", "loki__query")], input: 100, cached: 200, creation: 50, output: 30))
      expect(loop.state.context_tokens).to eq(380 + 10)
      tool_turn(loop, "b", usage_out([tc("b", "loki__query", { "i" => 1 })], input: 450))
      expect(loop.state.context_tokens).to eq(460)
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::CallLlm) # turn 2 <= keep_turns: nothing to fold yet
      loop.llm_completed(usage_out([tc("c", "loki__query", { "i" => 2 })], input: 500))
      loop.tool_completed(tool_out)
      flush(loop)

      cmd = loop.next_step
      expect(cmd).to be_a(Fleet::Workflows::Commands::Compact)
      expect(cmd.input.to_h).to include("run_id" => "run_1", "epoch" => 0, "turn" => 3, "keep_turns" => 2)
      expect(cmd.input.summary_model).to eq("default-fast")
      expect(cmd.input.tools.size).to eq(loop_tools.size)
      expect(loop.next_step.input.to_h).to eq(cmd.input.to_h)

      loop.compacted(Fleet::Workflows::Payloads::TranscriptCompactOutput.new(
                       epoch: 1, tokens_before: 600, tokens_after: 120, summarized_messages: 4,
                       model_used: "haiku", provider: "anthropic", cost_usd_micros: 2_000
                     ))
      audit = loop.next_step
      expect(audit).to be_a(Fleet::Workflows::Commands::RecordAudit)
      expect(audit.input.to_h).to include("run_id" => "run_1", "kind" => "transcript.compacted", "actor" => "platform")
      expect(audit.input.detail).to eq({ "turn" => 3, "epoch" => 1, "tokens_before_estimate" => 500 + 2,
                                         "tokens_before" => 600, "tokens_after" => 120, "context_window" => 1_000,
                                         "summarized_messages" => 4, "model" => "haiku", "provider" => "anthropic",
                                         "cost_usd_micros" => 2_000 })
      expect(loop.state.spend_usd_micros).to eq(32_000)
      loop.audited
      can = loop.next_step
      expect(can).to be_a(Fleet::Workflows::Commands::ContinueAsNew)
      expect(can.state.to_h).to include("epoch" => 1, "context_tokens" => 120,
                                        "compacted_at_turn" => 3, "continue_requested" => false,
                                        "continued_at_turn" => 3, "trust" => "suspicious",
                                        "tainted_by" => ["trigger: api event evt_1"])
      expect(can.state.compaction).to be_nil
      resumed = described_class.new(input, state: can.state, options: options, clock: clock)
      expect(resumed.next_step).to be_a(Fleet::Workflows::Commands::CallLlm)
      expect(resumed.cost).to include("context_budget" => 400, "epoch" => 1)
    end

    it "rate-limits compaction below the hard limit and uses the fallback window without any hint" do
      soft = described_class::Options.new(compact_keep_turns: 1, compact_threshold_percent: 90)
      plain = described_class.new(input, options: soft, clock: clock)
      boot(plain)
      expect(plain.cost).to include("context_budget" => (200_000 - 4_096) * 90 / 100)
      plain.state.compacted_at_turn = 0
      tool_turn(plain, "a", usage_out([tc("a", "loki__query")], input: 190_000))
      expect(plain.next_step).to be_a(Fleet::Workflows::Commands::CallLlm) # only 1 turn since the last compaction
      plain.state.turn = 10
      plain.state.phase = Fleet::Workflows::Phase::TURN
      expect(plain.next_step).to be_a(Fleet::Workflows::Commands::Compact)
    end

    it "sizes the budget from the window the brain reports unless the operator overrides it" do
      plain = described_class.new(input, clock: clock)
      boot(plain)
      tool_turn(plain, "a", usage_out([tc("a", "loki__query")], input: 10, window: 32_000))
      expect(plain.cost).to include("context_budget" => 32_000 - 4_096)
      boot(loop)
      tool_turn(loop, "b", usage_out([tc("b", "loki__query")], window: 32_000))
      expect(loop.cost).to include("context_budget" => 400)
    end

    it "continues as new when the history is large or Temporal suggests it, once per turn" do
      boot(loop)
      tool_turn(loop, "a", usage_out([tc("a", "loki__query")]))
      loop.history_observed(events: 10_000, suggested: false)
      can = loop.next_step
      expect(can).to be_a(Fleet::Workflows::Commands::ContinueAsNew)
      resumed = described_class.new(input, state: can.state, options: options, clock: clock)
      resumed.history_observed(events: 10_000, suggested: true)
      expect(resumed.next_step).to be_a(Fleet::Workflows::Commands::CallLlm) # already continued at this turn
      fresh = described_class.new(input, options: options, clock: clock)
      boot(fresh)
      tool_turn(fresh, "b", usage_out([tc("b", "loki__query")]))
      fresh.history_observed(events: 5, suggested: true)
      expect(fresh.next_step).to be_a(Fleet::Workflows::Commands::ContinueAsNew)
    end

    it "ignores the turn gap when the next request would not fit, and fails if compacting does not help" do
      boot(loop)
      loop.state.compacted_at_turn = 0
      tool_turn(loop, "a", usage_out([tc("a", "loki__query")], input: 900))
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::Compact) # 1 turn into a gap of 3, but 910 > 800
      loop.compacted(Fleet::Workflows::Payloads::TranscriptCompactOutput.new(epoch: 1, tokens_before: 910,
                                                                             tokens_after: 850))
      loop.audited
      can = loop.next_step
      expect(can).to be_a(Fleet::Workflows::Commands::ContinueAsNew)
      resumed = described_class.new(input, state: can.state, options: options, clock: clock)
      fin = resumed.next_step
      expect(fin).to be_a(Fleet::Workflows::Commands::Finish)
      expect(fin.outcome.status).to eq("failed")
      expect(fin.outcome.summary).to eq("context window exceeded: the next request needs about 850 tokens but " \
                                        "anthropic/claude-sonnet-5-5 allows 800 (window 1000 minus the output " \
                                        "reserve), and compaction at turn 1 did not bring it under")
    end

    it "fails cleanly when compaction of a request that cannot fit fails or folds nothing" do
      boot(loop)
      tool_turn(loop, "a", usage_out([tc("a", "loki__query")], input: 900))
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::Compact) # never compacted, turn 1 <= keep_turns
      loop.compact_failed("summarizer down")
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::Finish)
      expect(loop.outcome.summary).to start_with("context window exceeded: the next request needs about 910 tokens")

      noop = described_class.new(input, options: options, clock: clock)
      boot(noop)
      tool_turn(noop, "a", usage_out([tc("a", "loki__query")], input: 900))
      expect(noop.next_step).to be_a(Fleet::Workflows::Commands::Compact)
      noop.compacted(Fleet::Workflows::Payloads::TranscriptCompactOutput.new(epoch: 0, tokens_before: 910,
                                                                             tokens_after: 910))
      expect(noop.state.pending_audit).to be_nil
      expect(noop.next_step).to be_a(Fleet::Workflows::Commands::Finish)
      expect(noop.outcome.status).to eq("failed")
    end

    it "compacts once and retries when the provider rejects the request as too long" do
      boot(loop)
      tool_turn(loop, "a", usage_out([tc("a", "loki__query")], input: 100))
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::CallLlm)
      loop.llm_context_exceeded("prompt is too long")
      expect(loop.state.context_tokens).to eq(801)
      cmd = loop.next_step
      expect(cmd).to be_a(Fleet::Workflows::Commands::Compact)
      expect(cmd.input.turn).to eq(1)
      loop.compacted(Fleet::Workflows::Payloads::TranscriptCompactOutput.new(epoch: 1, tokens_before: 801,
                                                                             tokens_after: 120))
      loop.audited
      resumed = described_class.new(input, state: loop.next_step.state, options: options, clock: clock)
      retry_call = resumed.next_step
      expect(retry_call).to be_a(Fleet::Workflows::Commands::CallLlm)
      expect(retry_call.input.turn).to eq(2)
      resumed.llm_context_exceeded("prompt is too long")
      expect(resumed.next_step).to be_a(Fleet::Workflows::Commands::Finish)
      expect(resumed.outcome.summary).to eq("model call failed: prompt is too long (still too long after compacting)")
    end

    it "carries on uncompacted when the compaction activity fails" do
      boot(loop)
      3.times { |i| tool_turn(loop, i.to_s, usage_out([tc(i.to_s, "loki__query", { "i" => i })], input: 700)) }
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::Compact)
      loop.compact_failed("summarizer down")
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::CallLlm)
      expect(loop.state.compacted_at_turn).to eq(3)
      expect(loop.state.epoch).to eq(0)
    end
  end
end
# rubocop:enable RSpec/ExampleLength

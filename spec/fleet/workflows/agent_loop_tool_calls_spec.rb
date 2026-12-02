# typed: false
# frozen_string_literal: true

require "digest"
require "fleet/workflows"
require_relative "../../support/loop_helpers"

# The tool-call records the loop buffers for registry.record_tool_calls (design §8.4).
RSpec.describe Fleet::Workflows::AgentLoop do
  include LoopHelpers

  let(:clock) { -> { 1_000.0 } }
  let(:loop) { described_class.new(Factories.run_input(plan: loop_plan), clock: clock) }

  before { boot(loop) }

  # Records buffered since the last call, as hashes; clears the buffer like the executor.
  define_method(:take) do
    records = loop.state.call_records.map(&:to_h)
    loop.state.call_records = []
    records
  end

  define_method(:sha) { |text| Digest::SHA256.hexdigest(text) }

  it "records an allowed call as started, then finished with the sandbox's result" do
    turn(loop, [tc("a", "loki__query", { "q" => "x" })])
    started = take
    expect(started).to eq([{ "turn" => 1, "call" => { "id" => "a", "name" => "loki__query",
                                                      "arguments" => { "q" => "x" } },
                             "idempotency_key" => "run_1:1:a", "source" => "mcp", "status" => "started",
                             "decision" => { "action" => "allow", "source" => "yaml",
                                             "reason" => "loki__query allowed by catalog (risk read)",
                                             "remedies" => [] },
                             "duration_ms" => 0, "credentials_used" => [] }])
    loop.tool_completed(Fleet::Contracts::ToolInvokeOutput.new(status: "ok", content: "42", duration_ms: 12,
                                                               content_ref: "blob:1", credentials_used: ["loki"]))
    expect(take).to contain_exactly(include("status" => "finished", "result_status" => "ok", "duration_ms" => 12,
                                            "result_ref" => "blob:1",
                                            "credentials_used" => ["loki"], "result_sha256" => sha("42"),
                                            "decision" => started.first["decision"]))
  end

  it "names the kind of every call and the MCP server that answers it" do
    tools = loop_tools + [Factories.tool_schema(name: "loki__tail", server: "loki"),
                          Factories.tool_schema(name: "scripts__sig", source: "scripts")]
    plan = Factories.run_plan(tools: tools, cli_policy: Fleet::Contracts::CliPolicy.new(allow: ["^ls "]))
    l = described_class.new(Factories.run_input(plan: plan), clock: clock)
    boot(l)
    turn(l, [tc("m", "loki__tail"), tc("s", "scripts__sig"), tc("c", "shell", { "command" => "ls /" }),
             tc("b", "recall", { "key" => "k" }), tc("u", "nope")])
    3.times { l.tool_completed(tool_out) }
    l.builtin_completed("v")
    kinds = l.state.call_records.map(&:to_h).select { |r| %w[finished failed denied].include?(r["status"]) }
    expect(kinds.map { |r| [r["call"]["id"], r["source"], r["server"]] })
      .to eq([%w[m mcp loki], %w[s scripts scripts], ["c", "shell", nil], ["b", "builtin", nil],
              ["u", "unknown", nil]])
    no_finish = described_class.new(Factories.run_input, clock: clock)
    boot(no_finish)
    turn(no_finish, [tc("f", "finish", { "summary" => "ok" })])
    expect(no_finish.state.call_records.map(&:source)).to eq(["builtin"])
  end

  it "records sandbox denials, activity failures, policy denials and unknown tools" do
    appa = Fleet::Contracts::PolicyDecision.new(action: "deny", source: "appa", reason: "tainted")
    turn(loop, [tc("a", "loki__query"), tc("b", "loki__query", { "n" => 1 }), tc("c", "shell", { "command" => "rm x" }),
                tc("d", "nope")])
    take
    loop.tool_completed(Fleet::Contracts::ToolInvokeOutput.new(status: "denied", content: "no", decision: appa))
    loop.tool_failed("crashed")
    records = take.reject { |r| r["status"] == "started" }
    expect(records.map { |r| [r["call"]["id"], r["status"], r["result_status"]] })
      .to eq([["a", "denied", nil], %w[b failed error], ["c", "denied", nil], %w[d failed error]])
    expect(records[0]["decision"]).to eq(appa.to_h)
    expect(records[1]["decision"]).to include("source" => "yaml", "action" => "allow")
    expect(records[1]["result_sha256"]).to eq(sha("error: tool activity failed: crashed"))
    expect(records[2]["decision"]).to include("action" => "deny", "source" => "yaml")
    expect(records[3]).not_to have_key("decision")
  end

  it "links an approved call to its approval while it waits, starts and finishes" do
    turn(loop, [tc("d", "k8s__delete", { "pod" => "x" })])
    expect(take).to contain_exactly(include("status" => "awaiting_approval", "approval_id" => "run_1:1:d",
                                            "decision" => include("action" => "require_approval")))
    loop.next_step
    loop.approval_requested
    loop.approval_decided(Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:1:d", approved: true,
                                                                 approver: "alice"))
    loop.audited
    expect(take).to contain_exactly(include("status" => "started", "approval_id" => "run_1:1:d"))
    loop.tool_completed(tool_out(content: "deleted"))
    expect(take).to contain_exactly(include("status" => "finished", "approval_id" => "run_1:1:d"))
    expect(loop.state.approval_id).to be_nil
  end

  it "records a denied approval with the policy decision and clears a failed approved call's approval" do
    turn(loop, [tc("d", "k8s__delete", { "pod" => "x" }), tc("e", "k8s__delete", { "pod" => "y" })])
    take
    loop.next_step
    loop.approval_requested
    loop.approval_decided(Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:1:d", approved: false,
                                                                 approver: "bob"))
    expect(take).to contain_exactly(include("status" => "denied", "approval_id" => "run_1:1:d",
                                            "decision" => include("action" => "require_approval")))
    loop.audited
    loop.next_step
    loop.approval_requested
    loop.approval_decided(Fleet::Contracts::ApprovalDecision.new(request_id: "run_1:1:e", approved: true,
                                                                 approver: "bob"))
    loop.audited
    take
    loop.tool_failed("pod gone")
    expect(take).to contain_exactly(include("status" => "failed", "approval_id" => "run_1:1:e"))
    expect(loop.state.approval_id).to be_nil
    expect(loop.state.approved).to be(false)
  end

  describe "a remedy awaiting the OpenAPPA authority" do
    let(:remedy) { Factories.tool_schema(name: "execute_remedy_plan", source: "appa", idempotent: false) }
    let(:appa_id) { "run_1:appa:appa_0123" }
    let(:loop) do
      plan = loop_plan(tools: loop_tools + [remedy],
                       approvals: Fleet::Contracts::ApprovalSpec.new(approvers: ["U1"], timeout_seconds: 60,
                                                                     on_timeout: "approve"))
      described_class.new(Factories.run_input(plan: plan), clock: clock)
    end
    let(:awaiting) do
      Fleet::Contracts::ToolInvokeOutput.new(status: "awaiting_approval", approval_id: appa_id,
                                             content: "[appa] authority fleet-approval gave no answer")
    end

    define_method(:await_remedy) do
      turn(loop, [tc("r", "execute_remedy_plan", { "offer_id" => "o1" })])
      take
      expect(loop.next_step).to be_a(Fleet::Workflows::Commands::InvokeTool)
      loop.tool_completed(awaiting)
    end

    it "waits durably on the gateway's request, then runs the remedy again once approved" do
      await_remedy
      expect(loop.state.phase).to eq("waiting_approval")
      pending = loop.state.pending_approval
      expect([pending.id, pending.call.name, pending.approvers, pending.reason, pending.expires_at])
        .to eq([appa_id, "execute_remedy_plan", ["U1"], "OpenAPPA asks the fleet-approval authority",
                "1970-01-01T00:17:40Z"])
      expect(take).to contain_exactly(include("status" => "awaiting_approval", "approval_id" => appa_id,
                                              "decision" => include("action" => "require_approval",
                                                                    "source" => "appa")))
      wait = loop.next_step
      expect([wait.reason, wait.timeout_seconds]).to eq(["approval", 60.0])
      expect(loop.status["waiting_reason"]).to eq("waiting_approval")

      decision = Fleet::Contracts::ApprovalDecision.new(request_id: appa_id, approved: true, approver: "U1")
      loop.approval_decided(decision)
      expect(loop.next_step.decision.to_h).to eq(decision.to_h) # recorded on the gateway's row (idempotent)
      loop.audited
      again = loop.next_step
      expect([again.input.call.id, again.input.approved, again.input.approval_id]).to eq(["r", true, appa_id])
      take
      loop.tool_completed(tool_out(content: "[appa] Authorized. Call the tool again."))
      expect(take).to contain_exactly(include("status" => "finished", "approval_id" => appa_id))
      expect(loop.state.results.last.content).to eq("[appa] Authorized. Call the tool again.")
    end

    it "tells the model why when the approval is denied, under OpenAPPA's decision" do
      await_remedy
      take
      loop.approval_decided(Fleet::Contracts::ApprovalDecision.new(request_id: appa_id, approved: false,
                                                                   approver: "U1", note: "no"))
      expect(take).to contain_exactly(include("status" => "denied", "approval_id" => appa_id,
                                              "decision" => include("source" => "appa")))
      expect(loop.state.results.last.content).to eq("denied: approval denied by U1 (no)")
    end

    it "applies the plan's timeout policy, and never waits twice for one call" do
      await_remedy
      loop.wait_finished(timed_out: true)
      expect(loop.next_step.decision.to_h).to include("approver" => "timeout", "approved" => true)
      loop.audited
      loop.next_step
      take
      loop.tool_completed(awaiting) # still pending after an approval: an ordinary result
      expect(take).to contain_exactly(include("status" => "finished", "result_status" => "awaiting_approval"))
      expect(loop.state.results.last.content).to start_with("awaiting_approval: [appa] authority")
    end
  end

  it "records an approval wait cut short by cancel as failed" do
    turn(loop, [tc("d", "k8s__delete", { "pod" => "x" })])
    take
    loop.next_step
    loop.approval_requested
    loop.request_cancel
    loop.wait_finished(timed_out: false)
    expect(take).to contain_exactly(include("status" => "failed", "result_status" => "error",
                                            "approval_id" => "run_1:1:d"))
  end

  it "records builtins, human replies and the finish call" do
    turn(loop, [tc("1", "post_message", { "text" => "hi" }), tc("2", "load_skill", { "name" => "runbook" }),
                tc("3", "ask_human", { "question" => "Go?" }), tc("4", "ask_human", { "question" => "Again?" }),
                tc("5", "recall")])
    loop.builtin_completed("posted")
    loop.builtin_failed("missing")
    loop.next_step
    loop.human_asked
    loop.human_message(Fleet::Contracts::HumanMessage.new(from: "alice", text: "yes", at: "t"))
    loop.next_step
    loop.human_asked
    loop.wait_finished(timed_out: true)
    expect(take.map { |r| [r["call"]["id"], r["status"], r["result_status"], r["approval_id"]] })
      .to eq([["1", "finished", "ok", nil], ["2", "failed", "error", nil], ["3", "finished", "ok", nil],
              ["4", "failed", "error", nil], ["5", "failed", "error", nil]])
    flush(loop)
    turn(loop, [tc("f", "finish", { "summary" => "done" })])
    expect(take).to contain_exactly(include("turn" => 2, "status" => "finished", "idempotency_key" => "run_1:2:f"))
  end

  it "records the call that trips loop detection as failed" do
    3.times do
      turn(loop, [tc("x", "loki__query", { "q" => 1 })])
      loop.tool_completed(tool_out) unless loop.state.phase == Fleet::Workflows::Phase::FINISH
      flush(loop) if loop.state.phase == Fleet::Workflows::Phase::APPEND
    end
    last = take.last
    expect(last).to include("turn" => 3, "status" => "failed", "result_status" => "error")
    expect(last["result_sha256"]).to eq(sha(loop.outcome.summary))
  end
end

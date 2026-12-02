# typed: false
# frozen_string_literal: true

# End-to-end scenarios against a local Temporal dev server are long by nature.

require "fleet/workflows"
require_relative "../../support/temporal_harness"

RSpec.describe Fleet::Workflows::AgentRunWorkflow do
  include LoopHelpers
  include TemporalHarness

  before { WorkflowFakes::Script.reset! }

  let(:input) { Factories.run_input(plan: loop_plan) }
  let(:findings) { { "summary" => "s", "status" => "investigating" } }
  # k8s__delete served by a platform tool service, whose approved calls get approval tokens.
  let(:service_input) do
    delete = Factories.tool_schema(name: "k8s__delete", risk: "destructive", server: "k8s")
    plan = Factories.run_plan(tools: loop_tools.map { |t| t.name == "k8s__delete" ? delete : t },
                              mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "k8s", transport: "streamable",
                                                                                service: true)])
    Factories.run_input(plan: plan)
  end

  it "runs tools and builtins through to a recorded finish" do
    WorkflowFakes::Script.llm = [
      llm_out([tc("1", "loki__query", { "q" => "x" }), tc("2", "post_message", { "text" => "hi" }),
               tc("3", "load_skill", { "name" => "runbook" }), tc("4", "read_more", { "ref" => "blob:1" }),
               tc("5", "remember", { "key" => "k", "value" => "v" }), tc("6", "recall", { "key" => "k" }),
               tc("7", "recall", { "key" => "missing" }), tc("8", "report_findings", findings)]).to_h,
      llm_out([finish_call]).to_h
    ]
    WorkflowFakes::Script.tools = [tool_out(content: "42").to_h]
    result = start_run(input).result
    expect(result).to include("status" => "succeeded", "summary" => "done", "turns" => 2, "tool_calls" => 9)
    invoke = WorkflowFakes::Script.calls("tool.invoke").first
    expect(invoke).to include("_queue" => "sandbox-run_1", "_max_attempts" => 3, "idempotency_key" => "run_1:1:1")
    expect(invoke["call"]["arguments"]).to eq({ "q" => "x", "tenant" => "payments" })
    contents = WorkflowFakes::Script.calls("transcript.append").first["entries"].map { |e| e["content"] }
    expect(contents).to eq(["42", "posted", "skill body", "more", "stored k", "v", '(no value stored for "missing")',
                            "Findings recorded (version 1). Call report_findings again as you learn more."])
    expect(WorkflowFakes::Script.calls("notify.message").first).to include("kind" => "message", "_queue" => "control")
    expect(WorkflowFakes::Script.calls("sandbox.start").first).to include("task_queue" => "sandbox-run_1",
                                                                          "_queue" => "control")
    expect(WorkflowFakes::Script.calls("sandbox.stop").size).to eq(1)
    statuses = WorkflowFakes::Script.calls("registry.update_run").map { |c| c["changes"]["status"] }
    expect(statuses).to eq(%w[running succeeded]) # running once the sandbox is up
    records = WorkflowFakes::Script.calls("registry.record_tool_calls").flat_map { |c| c["calls"] }
    final = records.to_h { |r| [r["idempotency_key"], r["status"]] }
    expect(final).to eq((1..8).to_h { |i| ["run_1:1:#{i}", "finished"] }.merge("run_1:2:fin" => "finished"))
    expect(records.first).to include("idempotency_key" => "run_1:1:1", "status" => "started", "source" => "mcp")
    expect(records.to_h { |r| [r["call"]["name"], r["source"]] })
      .to include("loki__query" => "mcp", "post_message" => "builtin", "finish" => "builtin")
    # One OpenAPPA turn end, for the turn whose call the sandbox ran, on the sandbox's queue.
    expect(WorkflowFakes::Script.calls("tool.turn_end"))
      .to contain_exactly(include("run_id" => "run_1", "turn" => 1, "_queue" => "sandbox-run_1"))
  end

  it "goes on when the OpenAPPA turn end fails" do
    WorkflowFakes::Script.turn_end_fail = true
    WorkflowFakes::Script.llm = [llm_out([tc("1", "loki__query", { "q" => "x" })]).to_h, llm_out([finish_call]).to_h]
    WorkflowFakes::Script.tools = [tool_out(content: "42").to_h]
    expect(start_run(input).result).to include("status" => "succeeded")
    expect(WorkflowFakes::Script.calls("tool.turn_end")).not_to be_empty
  end

  it "requests approval, audits the decision and disables retries for mutating tools" do
    WorkflowFakes::Script.llm = [llm_out([tc("r", "k8s__restart", { "d" => "x" })]).to_h,
                                 llm_out([tc("d", "k8s__delete", { "pod" => "p" })]).to_h, llm_out([finish_call]).to_h]
    WorkflowFakes::Script.tools = [tool_out(content: "restarted").to_h, tool_out(content: "deleted").to_h]
    handle = start_run(service_input)
    wait_for { handle.query("status")["waiting_reason"] == "waiting_approval" }
    expect(handle.query("status")).to include("pending_approval_id" => "run_1:2:d", "turn" => 2)
    wait_for { WorkflowFakes::Script.calls("registry.update_run").size == 2 }
    expect(WorkflowFakes::Script.calls("registry.update_run").map { |c| c["changes"] })
      .to eq([{ "status" => "running" }, { "status" => "waiting_approval" }])
    awaiting = WorkflowFakes::Script.calls("registry.record_tool_calls").last["calls"]
    expect(awaiting).to contain_exactly(include("idempotency_key" => "run_1:2:d", "status" => "awaiting_approval",
                                                "approval_id" => "run_1:2:d"))
    expect(WorkflowFakes::Script.calls("approval.request").first).to include("tool_name" => "k8s__delete",
                                                                             "risk" => "destructive")
    handle.signal("approval", { "request_id" => "run_1:2:d", "approved" => true, "approver" => "alice" })
    expect(handle.result).to include("status" => "succeeded", "actions_taken" => ['k8s__restart({"d":"x"})',
                                                                                  'k8s__delete({"pod":"p"})'])
    expect(WorkflowFakes::Script.calls("tool.invoke").map { |c| c["_max_attempts"] }).to eq([1, 3])
    expect(WorkflowFakes::Script.calls("tool.invoke").last).to include("approved" => true, "approval_id" => "run_1:2:d",
                                                                       "approval_token" => "tok-run_1:2:d")
    expect(WorkflowFakes::Script.calls("registry.record_audit").first).to include("kind" => "approval_decided",
                                                                                  "actor" => "alice")
    expect(WorkflowFakes::Script.calls("approval.record_decision").first)
      .to include("request_id" => "run_1:2:d", "approved" => true, "approver" => "alice", "_queue" => "control",
                  "approved_call" => { "tool" => "delete", "pinned" => [], "expires_in_seconds" => 1800,
                                       "call" => tc("d", "k8s__delete", { "pod" => "p" }).to_h })
    expect(handle.query("cost")).to include("turns" => 3)
    statuses = WorkflowFakes::Script.calls("registry.update_run").map { |c| c["changes"]["status"] }
    expect(statuses).to eq(%w[running waiting_approval running succeeded])
  end

  it "denies when an approval times out" do
    plan = loop_plan(approvals: Fleet::Contracts::ApprovalSpec.new(timeout_seconds: 1))
    WorkflowFakes::Script.llm = [llm_out([tc("d", "k8s__delete", { "pod" => "p" })]).to_h, llm_out([finish_call]).to_h]
    expect(start_run(Factories.run_input(plan: plan)).result).to include("status" => "succeeded")
    contents = WorkflowFakes::Script.calls("transcript.append").first["entries"].map { |e| e["content"] }
    expect(contents).to eq(["denied: approval timed out after 1s"])
    expect(WorkflowFakes::Script.calls("registry.record_audit").first).to include("actor" => "timeout")
    expect(WorkflowFakes::Script.calls("approval.record_decision").first)
      .to include("approved" => false, "approver" => "timeout", "note" => "no decision within 1s")
    expect(WorkflowFakes::Script.calls("approval.record_decision").first).not_to have_key("approved_call")
  end

  it "asks a human, replays early signals and resumes on the reply" do
    WorkflowFakes::Script.llm = [llm_out([tc("q", "ask_human", { "question" => "Proceed?" })]).to_h,
                                 llm_out([finish_call]).to_h]
    handle = start_run(input, signal: "trigger_update", signal_args: [{ "alert" => "resolved" }])
    wait_for { handle.query("status")["waiting_reason"] == "waiting_human" }
    wait_for { WorkflowFakes::Script.calls("registry.update_run").size == 2 }
    handle.signal("human_message", { "from" => "bob", "text" => "go", "at" => "t" })
    expect(handle.result).to include("status" => "succeeded")
    statuses = WorkflowFakes::Script.calls("registry.update_run").map { |c| c["changes"]["status"] }
    expect(statuses).to eq(%w[running waiting_human running succeeded])
    appends = WorkflowFakes::Script.calls("transcript.append").map { |c| c["entries"].map { |e| e["content"] } }
    expect(appends).to eq([["Trigger update:\n{\"alert\":\"resolved\"}"], ["bob: go"]])
    expect(WorkflowFakes::Script.calls("notify.message").first).to include("kind" => "question", "text" => "Proceed?")
  end

  it "pauses, resumes and cancels gracefully with a final summary turn" do
    WorkflowFakes::Script.llm = [llm_out([tc("q", "ask_human", { "question" => "Proceed?" })]).to_h,
                                 llm_out([], text: "Wrapping up.").to_h]
    handle = start_run(input, signal: "pause")
    wait_for { handle.query("status")["waiting_reason"] == "paused" }
    handle.signal("resume")
    wait_for { handle.query("status")["waiting_reason"] == "waiting_human" }
    handle.signal("pause")
    handle.signal("human_message", { "from" => "bob", "text" => "go", "at" => "t" })
    wait_for { handle.query("status")["waiting_reason"] == "paused" }
    handle.signal("cancel")
    expect(handle.result).to include("status" => "canceled", "summary" => "Wrapping up.", "turns" => 2)
    final = WorkflowFakes::Script.calls("llm.complete").last
    # The tools stay in the final request (the cached prefix); the brain forbids calls.
    expect(final).to include("no_tools_final_turn" => true)
    expect(final["tools"]).to eq(WorkflowFakes::Script.calls("llm.complete").first["tools"])
  end

  it "answers queries before the loop exists" do
    workflow = described_class.new
    expect(workflow.status).to eq({ "phase" => "starting" })
    expect(workflow.cost).to eq({})
  end

  it "stops the sandbox and records cancellation on a hard cancel" do
    WorkflowFakes::Script.llm = [llm_out([tc("q", "ask_human", { "question" => "Proceed?" })]).to_h]
    WorkflowFakes::Script.stop_fail = true
    handle = start_run(input)
    wait_for { handle.query("status")["waiting_reason"] == "waiting_human" }
    handle.cancel
    expect { handle.result }.to raise_error(Temporalio::Error::WorkflowFailedError) { |e|
      expect(e.cause).to be_a(Temporalio::Error::CanceledError)
    }
    wait_for { WorkflowFakes::Script.calls("sandbox.stop").size == 1 }
    expect(WorkflowFakes::Script.calls("registry.update_run").last["changes"]).to eq({ "status" => "canceled" })
  end

  it "fails the run and records it when the workflow hits an unexpected error" do
    WorkflowFakes::Script.sandbox_start = { "bogus" => true }
    handle = start_run(input)
    expect { handle.result }.to raise_error(Temporalio::Error::WorkflowFailedError)
    expect(WorkflowFakes::Script.calls("registry.update_run").last["changes"]).to eq({ "status" => "failed" })
    expect(WorkflowFakes::Script.calls("sandbox.stop")).to be_empty
  end

  it "surfaces activity failures to the loop and the model" do
    WorkflowFakes::Script.skill_error = true
    WorkflowFakes::Script.llm = [
      llm_out([tc("1", "loki__query"), tc("2", "load_skill", { "name" => "runbook" })]).to_h, :fail
    ]
    WorkflowFakes::Script.tools = [:fail]
    expect(start_run(input).result).to include("status" => "failed",
                                               "summary" => "model call failed: model unavailable")
    contents = WorkflowFakes::Script.calls("transcript.append").first["entries"].map { |e| e["content"] }
    expect(contents).to eq(["error: tool activity failed: tool crashed", "error: skill missing"])
    expect(WorkflowFakes::Script.calls("sandbox.stop").size).to eq(1)
  end

  it "fails cleanly when the sandbox cannot start" do
    WorkflowFakes::Script.sandbox_start = :fail
    expect(start_run(input).result).to include("status" => "failed",
                                               "summary" => "sandbox failed to start: no capacity")
    expect(WorkflowFakes::Script.calls("sandbox.stop")).to be_empty
    expect(WorkflowFakes::Script.calls("registry.update_run").map { |c| c["changes"]["status"] }).to eq(["failed"])
  end

  it "writes buffered tool-call records from the cleanup path when the workflow fails" do
    WorkflowFakes::Script.llm = [llm_out([tc("1", "loki__query")]).to_h]
    WorkflowFakes::Script.record_fail = 1
    handle = start_run(input)
    expect { handle.result }.to raise_error(Temporalio::Error::WorkflowFailedError)
    writes = WorkflowFakes::Script.calls("registry.record_tool_calls")
    expect(writes.size).to eq(2)
    expect(writes.last["calls"]).to eq(writes.first["calls"])
    expect(writes.last["calls"]).to contain_exactly(include("idempotency_key" => "run_1:1:1", "status" => "started"))
    expect(WorkflowFakes::Script.calls("registry.update_run").last["changes"]).to eq({ "status" => "failed" })
    expect(WorkflowFakes::Script.calls("tool.invoke")).to be_empty
  end

  it "continues as new on the configured cadence" do
    WorkflowFakes::Script.llm = [llm_out([tc("1", "loki__query")]).to_h,
                                 llm_out([tc("2", "loki__query", { "b" => 1 })]).to_h,
                                 llm_out([finish_call]).to_h]
    WorkflowFakes::Script.tools = [tool_out.to_h, tool_out.to_h]
    handle = start_run(input, { "options" => { "continue_every" => 1 } })
    first_run = handle.result_run_id
    expect(handle.result).to include("status" => "succeeded", "turns" => 3)
    events = client.workflow_handle(handle.id, run_id: first_run).fetch_history.events
    expect(events.last.event_type).to eq(:EVENT_TYPE_WORKFLOW_EXECUTION_CONTINUED_AS_NEW)
    expect(WorkflowFakes::Script.calls("sandbox.start").size).to eq(1)
    expect(WorkflowFakes::Script.calls("sandbox.stop").size).to eq(1)
  end

  it "compacts the transcript when the context estimate is over budget, then continues as new" do
    big = Fleet::Contracts::Usage.new(input_tokens: 900)
    WorkflowFakes::Script.llm = [
      llm_out([tc("1", "loki__query")]).to_h,
      llm_out([tc("2", "loki__query", { "b" => 1 })]).to_h.merge("usage" => big.to_h),
      llm_out([finish_call]).to_h
    ]
    WorkflowFakes::Script.tools = [tool_out.to_h, tool_out.to_h]
    WorkflowFakes::Script.compact = { "epoch" => 1, "tokens_before" => 950, "tokens_after" => 90,
                                      "summarized_messages" => 3, "model_used" => "haiku",
                                      "provider" => "anthropic", "cost_usd_micros" => 1_000 }
    options = { "context_window" => 800, "output_reserve_tokens" => 0, "compact_keep_turns" => 1 }
    handle = start_run(input, { "options" => options })
    first_run = handle.result_run_id
    expect(handle.result).to include("status" => "succeeded", "turns" => 3, "spend_usd_micros" => 31_000)
    expect(WorkflowFakes::Script.calls("transcript.compact").first).to include("run_id" => "run_1", "epoch" => 0,
                                                                               "turn" => 2, "keep_turns" => 1)
    audit = WorkflowFakes::Script.calls("registry.record_audit").first
    expect(audit).to include("kind" => "transcript.compacted")
    expect(audit["detail"]).to include("epoch" => 1, "tokens_after" => 90, "cost_usd_micros" => 1_000)
    events = client.workflow_handle(handle.id, run_id: first_run).fetch_history.events
    expect(events.last.event_type).to eq(:EVENT_TYPE_WORKFLOW_EXECUTION_CONTINUED_AS_NEW)
    expect(handle.query("status")).to include("epoch" => 1)
  end

  it "continues as new when the history grows past the event threshold, keeping the epoch and spend" do
    WorkflowFakes::Script.llm = [llm_out([tc("1", "loki__query")]).to_h, llm_out([tc("2", "loki__query")]).to_h,
                                 llm_out([finish_call]).to_h]
    WorkflowFakes::Script.tools = [tool_out.to_h, tool_out.to_h]
    handle = start_run(input, { "options" => { "continue_history_events" => 25 } })
    first_run = handle.result_run_id
    expect(handle.result).to include("status" => "succeeded", "turns" => 3, "spend_usd_micros" => 30_000)
    events = client.workflow_handle(handle.id, run_id: first_run).fetch_history.events
    expect(events.size).to be < 60
    expect(events.last.event_type).to eq(:EVENT_TYPE_WORKFLOW_EXECUTION_CONTINUED_AS_NEW)
    expect(WorkflowFakes::Script.calls("transcript.compact")).to be_empty
  end

  it "keeps going when compaction fails while the next request still fits" do
    WorkflowFakes::Script.llm = [llm_out([tc("1", "loki__query")]).to_h, llm_out([finish_call]).to_h]
    WorkflowFakes::Script.tools = [tool_out(content: "x" * 4_000).to_h]
    WorkflowFakes::Script.compact = :fail
    options = { "context_window" => 2_000, "output_reserve_tokens" => 0, "compact_keep_turns" => 0,
                "compact_threshold_percent" => 25 }
    expect(start_run(input, { "options" => options }).result).to include("status" => "succeeded", "turns" => 2)
    expect(WorkflowFakes::Script.calls("transcript.compact").size).to eq(1)
    expect(WorkflowFakes::Script.calls("registry.record_audit")).to be_empty
  end

  it "fails cleanly instead of sending a request that cannot fit when compaction keeps failing" do
    WorkflowFakes::Script.llm = [llm_out([tc("1", "loki__query")]).to_h, llm_out([finish_call]).to_h]
    WorkflowFakes::Script.tools = [tool_out(content: "x" * 4_000).to_h]
    WorkflowFakes::Script.compact = :fail
    options = { "context_window" => 400, "output_reserve_tokens" => 0, "compact_keep_turns" => 0 }
    result = start_run(input, { "options" => options }).result
    expect(result).to include("status" => "failed", "turns" => 1)
    expect(result["summary"]).to start_with("context window exceeded: the next request needs about")
    expect(result["summary"]).to end_with("allows 400 (window 400 minus the output reserve), " \
                                          "and compaction at turn 1 did not bring it under")
    expect(WorkflowFakes::Script.calls("transcript.compact").size).to eq(1)
    expect(WorkflowFakes::Script.calls("llm.complete").size).to eq(1)
    expect(WorkflowFakes::Script.calls("sandbox.stop").size).to eq(1)
  end

  it "compacts again inside the turn gap when the next request would not fit" do
    big = Fleet::Contracts::Usage.new(input_tokens: 900)
    WorkflowFakes::Script.llm = [llm_out([tc("1", "loki__query")]).to_h.merge("usage" => big.to_h),
                                 llm_out([tc("2", "loki__query", { "b" => 1 })]).to_h.merge("usage" => big.to_h),
                                 llm_out([finish_call]).to_h]
    WorkflowFakes::Script.tools = [tool_out.to_h, tool_out.to_h]
    options = { "context_window" => 800, "output_reserve_tokens" => 0, "compact_keep_turns" => 1,
                "compact_min_turn_gap" => 10 }
    handle = start_run(input, { "options" => options })
    expect(handle.result).to include("status" => "succeeded", "turns" => 3)
    expect(WorkflowFakes::Script.calls("transcript.compact").map { |c| [c["epoch"], c["turn"]] })
      .to eq([[0, 1], [1, 2]])
    expect(WorkflowFakes::Script.calls("registry.record_audit").map { |a| a["detail"]["epoch"] }).to eq([1, 2])
    expect(handle.query("status")).to include("epoch" => 2)
  end

  it "compacts once and retries when the provider rejects the request as too long" do
    WorkflowFakes::Script.llm = [llm_out([tc("1", "loki__query")]).to_h, :too_long, llm_out([finish_call]).to_h]
    WorkflowFakes::Script.tools = [tool_out.to_h]
    handle = start_run(input)
    expect(handle.result).to include("status" => "succeeded", "turns" => 2)
    expect(WorkflowFakes::Script.calls("transcript.compact").map { |c| [c["epoch"], c["turn"]] }).to eq([[0, 1]])
    expect(WorkflowFakes::Script.calls("llm.complete").map { |c| c["turn"] }).to eq([1, 2, 2])
    expect(handle.query("status")).to include("epoch" => 1)
  end

  it "fails with the provider's reason when the request is still too long after compacting" do
    WorkflowFakes::Script.llm = [llm_out([tc("1", "loki__query")]).to_h, :too_long, :too_long]
    WorkflowFakes::Script.tools = [tool_out.to_h]
    result = start_run(input).result
    expect(result).to include("status" => "failed",
                              "summary" => "model call failed: prompt is too long (still too long after compacting)")
    expect(WorkflowFakes::Script.calls("transcript.compact").size).to eq(1)
    expect(WorkflowFakes::Script.calls("llm.complete").size).to eq(3)
  end

  it "ends a human wait at the wallclock deadline and warns when the final notification fails" do
    plan = loop_plan(budget: { max_wallclock_seconds: 2 }, output_channel: "#ops")
    WorkflowFakes::Script.notify_fail = true
    WorkflowFakes::Script.llm = [llm_out([tc("q", "ask_human", { "question" => "Proceed?" })]).to_h,
                                 llm_out([], text: "Out of time.").to_h]
    result = start_run(Factories.run_input(plan: plan)).result
    expect(result).to include("status" => "budget_exhausted", "summary" => "Out of time.")
    contents = WorkflowFakes::Script.calls("transcript.append").first["entries"].map { |e| e["content"] }
    expect(contents).to eq(["error: no human reply before the wallclock deadline"])
    expect(WorkflowFakes::Script.calls("notify.message").last).to include("kind" => "final")
  end
end

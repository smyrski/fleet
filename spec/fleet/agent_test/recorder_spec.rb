# typed: false
# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "yaml"
require "fleet/agent_test"
require "support/factories"

RSpec.describe Fleet::AgentTest::Recorder do
  subject(:recorder) { described_class.new(store) }

  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:now) { "2026-11-08T00:00:00Z" }
  let(:outcome) do
    Fleet::Contracts::RunOutcome.new(status: "succeeded", summary: "Rolled back.", turns: 3, tool_calls: 5)
  end

  define_method(:call) do |id, name, args = {}|
    Fleet::Contracts::ToolCall.new(id: id, name: name, arguments: args)
  end

  define_method(:message) do |seq, role, content = "", epoch: 0, **fields|
    store.append_message(Fleet::Registry::MessageRecord.new(id: "m#{epoch}-#{seq}", run_id: "run_1", epoch: epoch,
                                                            seq: seq, role: role, content: content,
                                                            created_at: now, **fields))
  end

  define_method(:cost) do |turn, model: "m", **usage|
    store.record_cost(Fleet::Registry::CostRecord.new(
                        run_id: "run_1", turn: turn, agent: Factories.agent_ref, root_run_id: "run_1",
                        provider: "anthropic", model: model, usage: Fleet::Contracts::Usage.new(**usage),
                        cost_usd_micros: 10, created_at: now
                      ))
  end

  define_method(:approval) do |id, decision|
    request = Fleet::Contracts::ApprovalRequest.new(id: id, run_id: "run_1", turn: 2, call: call("c3", "shell"),
                                                    reason: "r", expires_at: now)
    store.record_approval(Fleet::Registry::ApprovalRecord.new(request: request, decision: decision, created_at: now))
  end

  before do
    store.create_run(Factories.run_record(status: "succeeded", outcome: outcome, turns: 3, tool_calls: 5,
                                          spend_usd_micros: 1234))
    event = Factories.trigger_event(source: "alertmanager", labels: { "sev" => "critical" })
    store.record_trigger_event(Fleet::Registry::TriggerEventRecord.new(event: event, accepted: true, run_id: "run_1"))
    big = store.put_blob("full output", content_type: "text/plain")
    message(0, "system", "prompt")
    message(1, "user", "trigger")
    message(2, "assistant", "Looking.", tool_calls: [call("c1", "loki__query", { "q" => "x" }),
                                                     call("c2", "ask_human", { "question" => "ok?" })])
    message(3, "tool", "trunc", tool_call_id: "c1", content_ref: big)
    message(4, "tool", "alice: go ahead", tool_call_id: "c2")
    message(5, "assistant", tool_calls: [call("c3", "shell", { "command" => "kubectl rollout undo" }),
                                         call("c4", "shell", { "command" => "rm -rf /" }),
                                         call("c5", "scripts__x"), call("c6", "scripts__y"),
                                         call("c7", "ask_human", { "question" => "?" }), call("c8", "scripts__z")])
    message(6, "tool", "rolled back", tool_call_id: "c3")
    message(7, "tool", "denied: policy", tool_call_id: "c4")
    message(8, "tool", "error: boom", tool_call_id: "c5")
    message(9, "tool", "timeout: slow", tool_call_id: "c6")
    message(10, "tool", "no separator", tool_call_id: "c7")
    # compaction copied turn 2 into epoch 1, then the run finished
    message(0, "assistant", "", epoch: 1, tool_calls: message_calls_for_copy)
    message(1, "assistant", "Done.", epoch: 1, tool_calls: [call("c9", "finish", { "status" => "succeeded" })])
    cost(1, input_tokens: 100, output_tokens: 5)
    cost(1, model: "fallback", input_tokens: 1, output_tokens: 1, cached_tokens: 7, cache_creation_tokens: 3)
    cost(2, input_tokens: 50, output_tokens: 2)
    cost(-1, input_tokens: 999)
    approval("a1", Fleet::Contracts::ApprovalDecision.new(request_id: "a1", approved: true, approver: "@oncall",
                                                          note: "fine"))
    approval("a2", Fleet::Contracts::ApprovalDecision.new(request_id: "a2", approved: false, approver: "bob"))
    approval("a3", nil)
  end

  define_method(:message_calls_for_copy) do
    [call("c3", "shell", { "command" => "kubectl rollout undo" }), call("c4", "shell", { "command" => "rm -rf /" }),
     call("c5", "scripts__x"), call("c6", "scripts__y"), call("c7", "ask_human", { "question" => "?" }),
     call("c8", "scripts__z")]
  end

  it "turns the run into a fleet test case" do
    doc = recorder.record("run_1", rubric: ["names the deploy"])
    expect(doc["trigger"]).to eq("source" => "alertmanager", "payload" => { "text" => "hello" },
                                 "labels" => { "sev" => "critical" })
    expect(doc["model"].size).to eq(3)
    expect(doc["model"][0]).to eq(
      "text" => "Looking.",
      "tool_calls" => [{ "name" => "loki__query", "arguments" => { "q" => "x" }, "id" => "c1" },
                       { "name" => "ask_human", "arguments" => { "question" => "ok?" }, "id" => "c2" }],
      "usage" => { "input_tokens" => 101, "output_tokens" => 6, "cache_read_tokens" => 7,
                   "cache_creation_tokens" => 3 }
    )
    expect(doc["model"][1].keys).to eq(%w[tool_calls usage])
    expect(doc["model"][2]).to eq("text" => "Done.",
                                  "tool_calls" => [{ "name" => "finish", "arguments" => { "status" => "succeeded" },
                                                     "id" => "c9" }])
    expect(doc["tools"]).to eq([
                                 { "tool" => "loki__query", "arguments" => { "q" => "x" }, "result" => "full output" },
                                 { "tool" => "shell", "arguments" => { "command" => "kubectl rollout undo" },
                                   "result" => "rolled back" },
                                 { "tool" => "scripts__x", "arguments" => {}, "result" => "boom", "status" => "error" },
                                 { "tool" => "scripts__y", "arguments" => {}, "result" => "slow",
                                   "status" => "timeout" }
                               ])
    expect(doc["approvals"]).to eq([{ "approved" => true, "approver" => "@oncall", "note" => "fine" },
                                    { "approved" => false, "approver" => "bob" }])
    expect(doc["humans"]).to eq([{ "from" => "alice", "text" => "go ahead" }, { "text" => "no separator" }])
    expect(doc["expect"]).to eq("status" => "succeeded", "tools_called" => %w[loki__query shell])
    expect(doc["baseline"]).to eq("run_id" => "run_1", "bundle_hash" => "sha256:abc", "status" => "succeeded",
                                  "turns" => 3, "tool_calls" => 5, "cost_micros" => 1234, "summary" => "Rolled back.")
    expect(doc["rubric"]).to eq(["names the deploy"])
  end

  it "writes YAML the case loader accepts" do
    doc = recorder.record("run_1", rubric: ["names the deploy"])
    dir = Dir.mktmpdir("recorded")
    FileUtils.mkdir_p(File.join(dir, "tests", "cases"))
    path = File.join(dir, "tests", "cases", "rec.yaml")
    File.write(path, YAML.dump(doc))
    loaded = Fleet::AgentTest::Case.load(path, dir)
    expect([loaded.source, loaded.model.responses.size, loaded.tools.size, loaded.rubric, loaded.baseline["turns"]])
      .to eq(["alertmanager", 3, 4, ["names the deploy"], 3])
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "falls back to an api trigger and drops empty sections" do
    store.create_run(Factories.run_record(run_id: "run_2", trigger_id: "evt_gone", status: "failed",
                                          outcome: Fleet::Contracts::RunOutcome.new(status: "failed")))
    store.append_message(Fleet::Registry::MessageRecord.new(id: "r2", run_id: "run_2", epoch: 0, seq: 1,
                                                            role: "assistant", content: "Giving up.", created_at: now))
    expect(recorder.record("run_2")).to eq(
      "description" => "Recorded from run run_2 of payments/k8s-alert-triage (sha256:abc)",
      "trigger" => { "source" => "api" }, "model" => [{ "text" => "Giving up." }],
      "expect" => { "status" => "failed", "tools_called" => [] },
      "baseline" => { "run_id" => "run_2", "bundle_hash" => "sha256:abc", "status" => "failed", "turns" => 0,
                      "tool_calls" => 0, "cost_micros" => 0, "summary" => "" }
    )
  end

  it "refuses unknown and unfinished runs" do
    store.create_run(Factories.run_record(run_id: "run_3"))
    expect { recorder.record("nope") }.to raise_error(described_class::Error, "unknown run nope")
    expect do
      recorder.record("run_3")
    end.to raise_error(described_class::Error, /run_3 has not finished \(status running\)/)
  end
end

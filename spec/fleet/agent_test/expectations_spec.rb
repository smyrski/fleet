# typed: false
# frozen_string_literal: true

require "fleet/agent_test"

RSpec.describe Fleet::AgentTest::Expectations do
  let(:call_class) { Fleet::Contracts::ToolCall }
  let(:outcome) do
    Fleet::Contracts::RunOutcome.new(status: "succeeded", summary: "Workload: checkout\nOOMKilled", turns: 4,
                                     tool_calls: 5, actions_taken: ["shell({\"command\":\"kubectl rollout undo\"})"])
  end

  define_method(:message) do |id, role, content: "", calls: [], call_id: nil|
    Fleet::Registry::MessageRecord.new(id: id, run_id: "r", epoch: 0, seq: 0, role: role, content: content,
                                       tool_calls: calls, tool_call_id: call_id, created_at: "now")
  end

  define_method(:expectation) do |**fields|
    Fleet::AgentTest::Case::Expectation.new(**fields)
  end

  define_method(:want) do |**fields|
    Fleet::AgentTest::Case::CallExpectation.new(**fields)
  end

  describe ".calls" do
    it "pairs each model call with its result and the arguments the sandbox received" do
      messages = [
        message("a1", "assistant", calls: [call_class.new(id: "1", name: "loki__query", arguments: { "q" => "x" }),
                                           call_class.new(id: "2", name: "shell", arguments: { "command" => "rm" }),
                                           call_class.new(id: "3", name: "post_message")]),
        message("t1", "tool", content: "lines", call_id: "1"),
        message("t2", "tool", content: "denied: no", call_id: "2"),
        message("t3", "tool", content: "error: needs text", call_id: "3"),
        message("a2", "assistant", calls: [call_class.new(id: "4", name: "finish"),
                                           call_class.new(id: "5", name: "shell")])
      ]
      calls = described_class.calls(messages, { "1" => { "q" => "x", "tenant" => "payments" } })
      expect(calls.map { |c| [c.id, c.tool, c.status, c.result] }).to eq(
        [["1", "loki__query", "ok", "lines"], ["2", "shell", "denied", "denied: no"],
         ["3", "post_message", "error", "error: needs text"], ["4", "finish", "ok", nil],
         ["5", "shell", "skipped", nil]]
      )
      expect(calls.first.arguments).to eq("q" => "x", "tenant" => "payments")
      expect(calls[1].arguments).to eq("command" => "rm")
    end

    it "treats timeouts and unknown outcomes as errors" do
      expect(described_class.status_of("shell", "timeout: 30s")).to eq("error")
      expect(described_class.status_of("shell", "UNKNOWN_OUTCOME: maybe")).to eq("error")
    end
  end

  describe ".check" do
    let(:calls) do
      [described_class::Call.new(id: "1", tool: "shell", arguments: { "command" => "kubectl get pods" }, status: "ok",
                                 result: "pods"),
       described_class::Call.new(id: "2", tool: "shell", arguments: { "command" => "kubectl delete pod" },
                                 status: "denied", result: "denied: no")]
    end

    it "passes when every assertion holds" do
      expect(described_class.check(
               expectation(status: "succeeded", tools_called: ["shell"], tools_not_called: ["ask_human"],
                           calls: [want(tool: "shell", patterns: { "command" => /delete/ }, status: "denied"),
                                   want(tool: "shell", arguments: { "command" => "kubectl get pods" })],
                           summary_includes: ["OOMKilled"], summary_excludes: ["secret"],
                           actions_taken_includes: ["rollout undo"], max_turns: 4, max_tool_calls: 5,
                           max_cost_micros: 100),
               outcome, calls, 100
             )).to eq([])
    end

    it "reports every failed assertion" do
      failures = described_class.check(
        expectation(status: "failed", tools_called: %w[shell loki__query], tools_not_called: ["shell"],
                    calls: [want(tool: "shell", patterns: { "command" => /delete/ }),
                            want(tool: "notion__create_writeup", arguments: { "template" => "investigation" })],
                    summary_includes: ["panic"], summary_excludes: ["checkout"], actions_taken_includes: ["patch"],
                    max_turns: 3, max_tool_calls: 4, max_cost_micros: 99),
        outcome, calls, 100
      )
      expect(failures).to eq(
        [
          "status: expected failed, got succeeded (Workload: checkout)",
          "expected loki__query to be called",
          "expected shell not to be called, but it ran 1 time(s)",
          "expected a call to shell with status ok matching {\"command=~\":\"delete\"}; calls to shell: " \
          "ok {\"command\":\"kubectl get pods\"}; denied {\"command\":\"kubectl delete pod\"}",
          "expected a call to notion__create_writeup with status ok matching {\"template\":\"investigation\"}; " \
          "calls to notion__create_writeup: none",
          "summary does not include \"panic\"", "summary includes \"checkout\"",
          "actions_taken has no entry including \"patch\"",
          "turns: 4 exceeds the maximum of 3", "tool calls: 5 exceeds the maximum of 4",
          "cost_micros: 100 exceeds the maximum of 99"
        ]
      )
    end

    it "checks nothing when the case asserts nothing" do
      expect(described_class.check(expectation, outcome, [], 0)).to eq([])
    end
  end
end

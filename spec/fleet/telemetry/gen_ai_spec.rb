# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/telemetry/gen_ai"
require "fleet/telemetry/activity_tags"
require "support/factories"
require "support/telemetry_helpers"

RSpec.describe Fleet::Telemetry::GenAi do
  include TelemetryHelpers

  let(:c) { Fleet::Contracts }

  it "names a chat span after the requested model and records what answered, tokens and cost" do
    input = c::LlmCompleteInput.new(run_id: "run_1", turn: 2, model: c::ModelSpec.new(primary: "default-smart"),
                                    budget_remaining_usd_micros: 1)
    output = c::LlmCompleteOutput.new(message_id: "m", text: "secret plan", tool_calls: [], model_used: "claude-x",
                                      provider: "bedrock", cost_usd_micros: 4321, stop_reason: "end_turn",
                                      usage: c::Usage.new(input_tokens: 10, output_tokens: 5, cached_tokens: 7,
                                                          cache_creation_tokens: 3))
    expect(described_class.chat(input) { |span| described_class.completed(span, output).then { :done } }).to eq(:done)
    span = span_named("chat default-smart")
    expect(span.kind).to eq(:client)
    expect(span.attributes).to eq(
      "gen_ai.operation.name" => "chat", "gen_ai.request.model" => "default-smart", "gen_ai.request.max_tokens" => 4096,
      "gen_ai.conversation.id" => "run_1", "fleet.run_id" => "run_1", "fleet.turn" => 2,
      "gen_ai.provider.name" => "aws.bedrock", "gen_ai.response.model" => "claude-x",
      "gen_ai.usage.input_tokens" => 10, "gen_ai.usage.output_tokens" => 5,
      "gen_ai.usage.cache_read.input_tokens" => 7, "gen_ai.usage.cache_creation.input_tokens" => 3,
      "gen_ai.response.finish_reasons" => ["end_turn"], "fleet.cost.usd_micros" => 4321
    )
  end

  it "records each provider attempt" do
    expect { described_class.attempt("anthropic", "claude-y") { raise "overloaded" } }.to raise_error("overloaded")
    span = span_named("fleet.llm.attempt anthropic/claude-y")
    expect(span.attributes).to eq("gen_ai.provider.name" => "anthropic", "gen_ai.request.model" => "claude-y")
    expect(span.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
  end

  it "records tool executions with their status and policy decision, failing only real failures" do
    input = c::ToolInvokeInput.new(run_id: "run_1", turn: 1, call: c::ToolCall.new(id: "t1", name: "shell", arguments: {
                                                                                     "command" => "cat /etc/passwd"
                                                                                   }),
                                   tool: Factories.tool_schema(name: "shell", source: "shell"), idempotency_key: "k")
    denied = c::ToolInvokeOutput.new(status: "denied", duration_ms: 3,
                                     decision: c::PolicyDecision.new(action: "deny", source: "appa"))
    described_class.execute_tool(input) { |span| described_class.tool_result(span, denied) }
    described_class.execute_tool(input) do |span|
      described_class.tool_result(span, c::ToolInvokeOutput.new(status: "error"))
    end
    first, second = spans
    expect(first.name).to eq("execute_tool shell")
    expect(first.attributes).to eq(
      "gen_ai.operation.name" => "execute_tool", "gen_ai.tool.name" => "shell", "gen_ai.tool.call.id" => "t1",
      "fleet.tool.source" => "shell", "fleet.run_id" => "run_1", "fleet.turn" => 1, "fleet.tool.status" => "denied",
      "fleet.tool.duration_ms" => 3, "fleet.policy.action" => "deny", "fleet.policy.source" => "appa"
    )
    expect(first.status.code).to eq(OpenTelemetry::Trace::Status::UNSET)
    expect(second.attributes).not_to have_key("fleet.policy.action")
    expect(second.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
  end

  it "records MCP tools/call client spans" do
    described_class.mcp_call("loki", "query") { nil }
    span = span_named("tools/call query")
    expect(span.kind).to eq(:client)
    expect(span.attributes).to eq("mcp.method.name" => "tools/call", "gen_ai.tool.name" => "query",
                                  "fleet.mcp.server" => "loki")
  end

  describe Fleet::Telemetry::ActivityTags do
    # The activity itself: answers its first argument.
    let(:next_inbound) do
      Class.new(Temporalio::Worker::Interceptor::Activity::Inbound) do
        define_method(:execute) { |input| input.args.first }
      end.new(nil)
    end
    let(:run) do
      lambda do |args|
        inbound = described_class.new.intercept_activity(next_inbound)
        input = Temporalio::Worker::Interceptor::Activity::ExecuteInput.new(proc: nil, args: args, result_hint: nil,
                                                                            headers: {})
        Fleet::Telemetry.span("RunActivity:x") { inbound.execute(input) }
      end
    end

    it "tags the activity span with the run id from the input" do
      expect(run.call([{ "run_id" => "run_9" }])).to eq({ "run_id" => "run_9" })
      expect(run.call([{ "run_id" => 3 }])).to eq({ "run_id" => 3 })
      expect(run.call(["not a hash"])).to eq("not a hash")
      expect(spans.map(&:attributes)).to eq([{ "fleet.run_id" => "run_9" }, {}, {}])
    end
  end
end

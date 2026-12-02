# typed: false
# frozen_string_literal: true

require "fleet/sandbox/activities"
require "support/sandbox_helpers"

RSpec.describe Fleet::Sandbox::BuiltinHooks do
  include SandboxHelpers

  let(:appa) do
    Fleet::Sandbox::Appa::Client.new(url: SandboxHelpers::APPA_URL, enforcement: "enforce", session_id: "run_1",
                                     logger: Logger.new(nil))
  end
  let(:hooks) { described_class.new(appa) }
  let(:spawn_tool) { Factories.tool_schema(name: "spawn_subagent", source: "builtin") }
  let(:spawn_args) { { "agent" => "log-digger", "task" => "t" } }
  let(:spawn_call) { tool_call(id: "s1", name: "spawn_subagent", arguments: spawn_args) }
  let(:input) { invoke_input(call: spawn_call, tool: spawn_tool) }
  let(:details) { lambda(&:_activity_definition_details) }

  let(:hook_body) do
    lambda do |event, extra = {}|
      { "protocol" => 1, "adapter" => "kagent", "event" => event, "root_id" => "run_1",
        "tool" => "builtin:spawn_subagent", "arguments" => spawn_args, "call_id" => "s1" }.merge(extra)
    end
  end

  it "reports a builtin call as a tool_call and returns the allowed decision with no content" do
    stub_appa_hook("tool_call", { "protocol" => 1, "decision" => "allow_call" })
    activity = Fleet::Sandbox::Activities::BuiltinCall.new(hooks)
    expect(details.call(Fleet::Sandbox::Activities::BuiltinCall)[:activity_name]).to eq("tool.builtin_call")
    out = activity.execute(input.to_h)
    expect(out).to include("status" => "ok", "content" => "")
    expect(out["decision"]).to include("action" => "allow", "source" => "appa")
    expect(a_request(:post, "#{SandboxHelpers::APPA_URL}/hook").with(body: hook_body.call("tool_call")))
      .to have_been_made.once
  end

  it "denies a builtin call the runtime denies, with its feedback and offers" do
    stub_appa_hook("tool_call", { "protocol" => 1, "decision" => "deny_call", "feedback" => "[appa] Blocked",
                                  "offers" => [{ "offer_id" => "o1" }], "review" => [] })
    out = hooks.call(input)
    expect(out.status).to eq("denied")
    expect(out.content).to eq("[appa] Blocked")
    expect(out.decision.remedies.map(&:offer_id)).to eq(["o1"])
  end

  it "reports a builtin's content as its tool_result and returns what the model may read" do
    stub_appa_hook("tool_result", { "protocol" => 1, "decision" => "ack" })
    activity = Fleet::Sandbox::Activities::BuiltinResult.new(hooks)
    expect(details.call(Fleet::Sandbox::Activities::BuiltinResult)[:activity_name]).to eq("tool.builtin_result")
    payload = Fleet::Workflows::Payloads::BuiltinResultInput.new(invoke: input, content: "answer")
    expect(activity.execute(payload.to_h)).to include("status" => "ok", "content" => "answer", "total_bytes" => 6)
    expected = hook_body.call("tool_result", "outcome" => { "status" => "success", "body" => "answer" })
    expect(a_request(:post, "#{SandboxHelpers::APPA_URL}/hook").with(body: expected)).to have_been_made.once
  end

  it "returns a sanitizer's rewrite or a block in place of the content" do
    stub_appa_hook("tool_result", { "protocol" => 1, "decision" => "deliver_value", "value" => "\"[redacted]\"" })
    expect(hooks.result(input, "token=abc").content).to eq("[redacted]")
    WebMock.reset!
    stub_appa_hook("tool_result", { "protocol" => 1, "decision" => "block", "reason" => "no" })
    expect(hooks.result(input, "x").status).to eq("denied")
  end
end

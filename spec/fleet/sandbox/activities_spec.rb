# typed: false
# frozen_string_literal: true

require "fleet/sandbox/activities"
require "support/sandbox_helpers"

RSpec.describe Fleet::Sandbox::Activities do
  include SandboxHelpers

  let(:cancellation) { Temporalio::Cancellation.new }
  let(:context) { instance_double(Temporalio::Activity::Context, cancellation: cancellation) }
  let(:details) { lambda(&:_activity_definition_details) }

  before { allow(Temporalio::Activity::Context).to receive(:current).and_return(context) }

  it "names the activities as the workflow expects" do
    expect(details.call(Fleet::Sandbox::Activities::ToolInvoke)[:activity_name]).to eq("tool.invoke")
    expect(details.call(Fleet::Sandbox::Activities::ToolReadMore)[:activity_name]).to eq("tool.read_more")
    expect(details.call(Fleet::Sandbox::Activities::ToolInvoke)[:activity_cancel_raise]).to be(false)
  end

  it "parses the input, heartbeats through the context, and returns a hash" do
    invoke = Fleet::Sandbox::Invoke.allocate
    allow(context).to receive(:heartbeat)
    allow(invoke).to receive(:call) do |input, heartbeat:, canceled:|
      heartbeat.call
      expect(input.tool.name).to eq("shell")
      expect(canceled.call).to be(false)
      ok_output
    end
    input = invoke_input(call: tool_call, tool: shell_tool)
    result = Fleet::Sandbox::Activities::ToolInvoke.new(invoke).execute(input.to_h)
    expect(result).to include("status" => "ok", "content" => "posted")
    expect(context).to have_received(:heartbeat)
  end

  it "serves read_more slices with defaults" do
    outputs = Fleet::Sandbox::Outputs.new(File.join(scratch, "out"))
    outputs.store("c1", "abcdef", 2)
    activity = Fleet::Sandbox::Activities::ToolReadMore.new(outputs)
    expect(activity.execute({ "ref" => "sandbox:c1" })).to include("content" => "abcdef", "offset" => 0, "eof" => true)
    expect(activity.execute({ "ref" => "sandbox:c1", "offset" => 2, "limit" => 2 })).to include("content" => "cd")
  end

  it "ends the turn on the OpenAPPA runtime with the verified wire shape" do
    appa = Fleet::Sandbox::Appa::Client.new(url: SandboxHelpers::APPA_URL, enforcement: "enforce", session_id: "run_1",
                                            logger: Logger.new(nil))
    stub_appa_hook("turn_end", { "protocol" => 1, "decision" => "ack" })
    activity = Fleet::Sandbox::Activities::TurnEnd.new(appa)
    expect(details.call(Fleet::Sandbox::Activities::TurnEnd)[:activity_name]).to eq("tool.turn_end")
    expect(activity.execute({ "run_id" => "run_1", "turn" => 3 })).to eq("run_id" => "run_1", "turn" => 3)
    expect(a_request(:post, "#{SandboxHelpers::APPA_URL}/hook")
             .with(body: { "protocol" => 1, "adapter" => "kagent", "event" => "turn_end", "root_id" => "run_1" }))
      .to have_been_made.once
  end
end

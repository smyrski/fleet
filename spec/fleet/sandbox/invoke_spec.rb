# typed: false
# frozen_string_literal: true

require "logger"
require "stringio"
require "fleet/sandbox/invoke"
require "support/sandbox_helpers"

RSpec.describe Fleet::Sandbox::Invoke do
  include SandboxHelpers

  let(:log) { StringIO.new }
  let(:appa) do
    Fleet::Sandbox::Appa::Client.new(url: SandboxHelpers::APPA_URL, enforcement: "enforce", session_id: "run_1",
                                     logger: Logger.new(log))
  end
  let(:mcp) { Fleet::Sandbox::McpClients.allocate }
  let(:invoke) do
    policy = Fleet::Contracts::CliPolicy.new(allow: ["^echo", "^sleep"], require_approval: ["^kubectl rollout"])
    shell = Fleet::Sandbox::Shell.new(policy: policy, scratch_dir: File.join(scratch, "shell"))
    outputs = Fleet::Sandbox::Outputs.new(File.join(scratch, "out"))
    described_class.new(appa: appa, mcp: mcp, shell: shell, outputs: outputs,
                        markers_dir: File.join(scratch, "calls"), logger: Logger.new(log))
  end
  let(:shell_input) do
    lambda do |command, approved: false, tool: shell_tool|
      invoke_input(call: tool_call(name: "shell", arguments: { "command" => command }), tool: tool, approved: approved)
    end
  end

  before do
    stub_appa_hook("tool_call", { decision: "allow_call" })
    stub_appa_hook("tool_result", { decision: "ack" })
  end

  describe "shell tools" do
    it "runs an allowed command, caps the output, and records markers" do
      output = invoke.call(shell_input.call("echo hello; echo oops >&2"))
      expect(output.status).to eq("ok")
      expect(output.exit_code).to eq(0)
      expect(output.content).to eq("hello\n\n[stderr]\noops\n")
      expect(output.duration_ms).to be >= 0
      expect(Dir.children(File.join(scratch, "calls")).sort).to eq(%w[run_1_1_call_1.finished run_1_1_call_1.started])
    end

    it "keeps large outputs for read_more" do
      output = invoke.call(shell_input.call("echo #{'x' * 100}"))
      expect(output.content_ref).to eq("sandbox:run_1_1_call_1")
      expect(output.total_bytes).to eq(101)
      expect(output.content).to include("[output truncated: showing 40 of 101 bytes")
    end

    it "denies by yaml policy without running" do
      output = invoke.call(shell_input.call("rm -rf /"))
      expect(output.status).to eq("denied")
      expect(output.decision.to_h).to include("action" => "deny", "source" => "yaml")
      expect(output.content).to include("matches no allow pattern")
      results = a_request(:post, "#{SandboxHelpers::APPA_URL}/hook").with do |r|
        JSON.parse(r.body)["event"] == "tool_result"
      end
      expect(results).not_to have_been_made
      expect(Dir.exist?(File.join(scratch, "calls"))).to be(false)
    end

    it "asks for approval when the policy requires it and runs once approved" do
      output = invoke.call(shell_input.call("kubectl rollout restart deploy/x"))
      expect(output.status).to eq("denied")
      expect(output.decision.action).to eq("require_approval")
      gated = shell_tool(requires_approval: true)
      expect(invoke.call(shell_input.call("echo ok", approved: true, tool: gated)).status).to eq("ok")
      unapproved = invoke.call(shell_input.call("echo ok", tool: gated))
      expect(unapproved.decision.reason).to eq("shell requires approval")
    end

    it "reports a shell that cannot isolate its network as a tool error" do
      allow(invoke.instance_variable_get(:@shell)).to receive(:run)
        .and_raise(Fleet::Sandbox::Shell::Error, "no network namespace")
      output = invoke.call(shell_input.call("echo hi"))
      expect([output.status, output.content]).to eq(["error", "Fleet::Sandbox::Shell::Error: no network namespace"])
    end

    it "reports timeouts and cancellation" do
      slow = shell_tool(timeout_seconds: 1)
      stub_const("Fleet::Sandbox::Subprocess::POLL_INTERVAL", 0.01)
      allow(Fleet::Sandbox::Subprocess).to receive(:run).and_wrap_original do |original, argv, options|
        quick = Fleet::Sandbox::Subprocess::Options.new(env: options.env, timeout: 0.2, chdir: options.chdir,
                                                        heartbeat: options.heartbeat, canceled: options.canceled)
        original.call(argv, quick)
      end
      expect(invoke.call(shell_input.call("sleep 5", tool: slow)).status).to eq("timeout")
      canceled = invoke.call(shell_input.call("sleep 5", tool: slow), canceled: -> { true })
      expect(canceled.status).to eq("error")
    end

    it "returns UNKNOWN_OUTCOME when a started marker has no finished marker" do
      FileUtils.mkdir_p(File.join(scratch, "calls"))
      File.write(File.join(scratch, "calls", "run_1_1_call_1.started"), "t")
      output = invoke.call(shell_input.call("echo hi"))
      expect(output.status).to eq("unknown_outcome")
      expect(output.content).to include("not re-run")
      File.write(File.join(scratch, "calls", "run_1_1_call_1.finished"), "t")
      expect(invoke.call(shell_input.call("echo hi")).status).to eq("ok")
    end
  end

  describe "OpenAPPA gates" do
    it "denies on tool_call and maps remedies" do
      stub_appa_hook("tool_call",
                     { decision: "deny_call", feedback: "leak", offers: [{ offer_id: "a" }],
                       review: [{ offer_id: "a", text: "approve?" }] })
      output = invoke.call(shell_input.call("echo hi"))
      expect(output.status).to eq("denied")
      expect(output.decision.source).to eq("appa")
      expect(output.decision.remedies.first.to_h).to include("kind" => "authority", "offer_id" => "a")
    end

    it "applies tool_result replacement" do
      stub_appa_hook("tool_result", { decision: "replace_output", output: "[redacted]" })
      expect(invoke.call(shell_input.call("echo secret")).content).to eq("[redacted]")
    end
  end

  describe "mcp and scripts tools" do
    let(:ids) { { call_id: "call_1", approval_token: nil, idempotency_key: "run_1:1:call_1" } }

    it "merges pinned arguments and calls the server tool without the prefix" do
      allow(mcp).to receive(:call).with("loki", "query", { "q" => "x", "tenant" => "pay" }, **ids)
                                  .and_return("lines")
      call = tool_call(name: "loki__query", arguments: { "q" => "x", "tenant" => "me" })
      output = invoke.call(invoke_input(call: call, tool: loki_tool))
      expect(output.status).to eq("ok")
      expect(output.content).to eq("lines")
    end

    it "routes scripts tools to the scripts server" do
      allow(mcp).to receive(:call).with("scripts", "crash_signature", { "logs" => "l" }, **ids)
                                  .and_return("{}")
      tool = Factories.tool_schema(name: "scripts__crash_signature", source: "scripts")
      input = invoke_input(call: tool_call(name: tool.name, arguments: { "logs" => "l" }), tool: tool)
      expect(invoke.call(input).content).to eq("{}")
    end

    it "waits for a slow call that finishes within its timeout, without a heartbeat" do
      allow(mcp).to receive(:call) do
        sleep 1.2
        "late"
      end
      tool = Factories.tool_schema(name: "loki__query", source: "mcp", server: "loki", timeout_seconds: 5)
      input = invoke_input(call: tool_call(name: "loki__query"), tool: tool)
      expect(invoke.call(input).content).to eq("late")
      expect(invoke.call(input, canceled: -> { false }).content).to eq("late")
    end

    it "times out, heartbeats, honors cancellation, and surfaces errors" do
      beats = 0
      allow(mcp).to receive(:call) { sleep 3 }
      input = invoke_input(call: tool_call(name: "loki__query"), tool: loki_tool)
      expect(invoke.call(input, heartbeat: -> { beats += 1 }).status).to eq("timeout")
      expect(beats).to be >= 1
      expect(invoke.call(input, canceled: -> { true }).status).to eq("timeout")
      allow(mcp).to receive(:call).and_raise(Fleet::Sandbox::McpClients::Error, "no tool")
      failed = invoke.call(input)
      expect(failed.status).to eq("error")
      expect(failed.content).to eq("Fleet::Sandbox::McpClients::Error: no tool")
    end

    it "rejects tools without a server or with an unknown source" do
      no_server = Factories.tool_schema(name: "x", source: "mcp")
      output = invoke.call(invoke_input(call: tool_call(name: "x"), tool: no_server))
      expect(output.content).to include("names no MCP server")
      odd = Factories.tool_schema(name: "ask_human", source: "builtin")
      output = invoke.call(invoke_input(call: tool_call(name: "ask_human"), tool: odd))
      expect(output.status).to eq("error")
      expect(output.content).to include("unsupported tool source")
    end
  end

  describe "execute_remedy_plan" do
    let(:remedy_tool) { Factories.tool_schema(name: "execute_remedy_plan", source: "appa", timeout_seconds: 2) }
    let(:remedy_input) do
      invoke_input(call: tool_call(name: "execute_remedy_plan", arguments: { "offer_id" => "abc" }), tool: remedy_tool)
    end

    it "executes the offer on the runtime instead of gating and running a tool" do
      allow(appa).to receive(:execute_remedy)
        .and_return(Fleet::Contracts::ToolInvokeOutput.new(status: "ok", content: "[appa] Authorized."))
      output = invoke.call(remedy_input, heartbeat: -> {})
      expect([output.status, output.content]).to eq(["ok", "[appa] Authorized."])
      expect(appa).to have_received(:execute_remedy).with(remedy_input.call, remedy_tool, timeout: 2)
      expect(a_request(:post, "#{SandboxHelpers::APPA_URL}/hook")).not_to have_been_made
    end

    it "times out while the plan waits longer than the tool allows" do
      allow(appa).to receive(:execute_remedy) { sleep 5 }
      output = invoke.call(remedy_input, heartbeat: -> {})
      expect([output.status, output.content]).to eq(["timeout", "execute_remedy_plan gave no answer within 2s"])
    end

    context "with the authority relay" do
      let(:relay) { instance_double(Fleet::Sandbox::Appa::Relay) }
      let(:relayed) do
        described_class.new(appa: appa, mcp: mcp, shell: invoke.instance_variable_get(:@shell),
                            outputs: invoke.instance_variable_get(:@outputs), relay: relay,
                            markers_dir: File.join(scratch, "calls"), logger: Logger.new(log))
      end
      let(:no_answer) do
        Fleet::Contracts::ToolInvokeOutput.new(
          status: "ok", content: "[appa] authority fleet-approval gave no answer; the offer stands"
        )
      end

      before do
        allow(relay).to receive(:hold) { |**, &blk| blk.call }
        allow(appa).to receive(:execute_remedy).and_return(no_answer)
      end

      it "reports the remedy as awaiting the approval the gateway answered pending" do
        allow(relay).to receive(:pending).and_return("run_1:appa:x")
        output = relayed.call(remedy_input, heartbeat: -> {})
        expect([output.status, output.approval_id, output.content])
          .to eq(["awaiting_approval", "run_1:appa:x", no_answer.content])
        expect(log.string).to include("appa remedy call_1 awaits approval run_1:appa:x")
        expect(relay).to have_received(:hold).with(wait_ms: 2000).once
      end

      it "returns the runtime's reply as it is when nothing is pending" do
        allow(relay).to receive(:pending).and_return(nil)
        output = relayed.call(remedy_input, heartbeat: -> {})
        expect([output.status, output.approval_id]).to eq(["ok", nil])
        expect(relay).to have_received(:hold).with(wait_ms: 2000).once
      end

      it "fails the remedy when another sandbox keeps the relay port" do
        allow(relay).to receive(:hold).and_raise(Fleet::Sandbox::Appa::Relay::Busy, "port busy")
        expect(relayed.call(remedy_input, heartbeat: -> {}).to_h).to include("status" => "error",
                                                                             "content" => "port busy")
      end
    end
  end
end

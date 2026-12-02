# typed: false
# frozen_string_literal: true

require "logger"
require "stringio"
require "fleet/sandbox/appa/client"
require "support/sandbox_helpers"

# Wire shapes follow OpenAPPA v0.38.1 appa-runtime-api/src/wire.rs (ADR-0008 appendix).
RSpec.describe Fleet::Sandbox::Appa::Client do
  include SandboxHelpers

  let(:log) { StringIO.new }
  let(:logger) { Logger.new(log) }
  let(:client) { described_class.new(url: SandboxHelpers::APPA_URL, enforcement: "enforce", session_id: "run_1", logger: logger) }
  let(:observer) { described_class.new(url: SandboxHelpers::APPA_URL, enforcement: "observe", session_id: "run_1", logger: logger) }
  let(:call) { tool_call(name: "slack__post", arguments: { "channel" => "#ops" }) }
  let(:envelope) { { "protocol" => 1, "adapter" => "kagent", "root_id" => "run_1" } }

  define_method(:sent) do |event, fields = {}|
    a_request(:post, "#{SandboxHelpers::APPA_URL}/hook").with do |req|
      JSON.parse(req.body) == envelope.merge("event" => event).merge(fields)
    end
  end

  it "rejects unknown enforcement modes" do
    expect { described_class.new(url: SandboxHelpers::APPA_URL, enforcement: "maybe", session_id: "x") }
      .to raise_error(ArgumentError)
  end

  describe "#healthy?" do
    it "reports the runtime health endpoint" do
      stub_request(:get, "#{SandboxHelpers::APPA_URL}/health").to_return(status: 200, body: "ok")
      expect(client.healthy?).to be(true)
      stub_request(:get, "#{SandboxHelpers::APPA_URL}/health").to_return(status: 503)
      expect(client.healthy?).to be(false)
      stub_request(:get, "#{SandboxHelpers::APPA_URL}/health").to_raise(Errno::ECONNREFUSED)
      expect(client.healthy?).to be(false)
    end
  end

  describe "#session_start" do
    it "opens the run's root trajectory with nothing but its id" do
      stub_appa_hook("session_start", { protocol: 1, decision: "ack" })
      client.session_start
      expect(sent("session_start")).to have_been_made
    end

    it "raises in enforce mode when the runtime is down or refuses, warns in observe mode" do
      stub_request(:post, "#{SandboxHelpers::APPA_URL}/hook").to_raise(Errno::ECONNREFUSED)
      expect { client.session_start }.to raise_error(Fleet::Sandbox::Appa::Error, /runtime unreachable/)
      expect { observer.session_start }.not_to raise_error
      expect(log.string).to include("ECONNREFUSED")
      stub_appa_hook("session_start", { protocol: 1, decision: "refuse", class: "policy_unavailable", detail: "down" },
                     status: 409)
      expect { client.session_start }
        .to raise_error(Fleet::Sandbox::Appa::Error, /failed: appa refused \(policy_unavailable\): down/)
    end
  end

  describe "#tool_call" do
    it "sends the kagent raw spelling and returns an allow decision" do
      stub_appa_hook("tool_call", { protocol: 1, decision: "allow_call" })
      decision = client.tool_call(call, slack_tool)
      expect(decision.allowed?).to be(true)
      expect(decision.to_policy_decision.action).to eq("allow")
      expect(sent("tool_call", "tool" => "mcp:slack/post", "arguments" => { "channel" => "#ops" },
                               "call_id" => "call_1")).to have_been_made
    end

    it "spells built-ins and shell as builtin:<name>" do
      stub_appa_hook("tool_call", { protocol: 1, decision: "allow_call" })
      client.tool_call(tool_call, shell_tool)
      expect(sent("tool_call", "tool" => "builtin:shell", "arguments" => {}, "call_id" => "call_1")).to have_been_made
    end

    it "maps a denial's feedback, offers and review to a PolicyDecision" do
      offers = [{ offer_id: "0123456789abcdef" },
                { offer_id: "1111111111111111", input_sanitizer: { name: "redact-email", target: "text",
                                                                   description: "drop addresses" } },
                { offer_id: "2222222222222222", returns: { sanitizer: "attest-schema" } },
                { offer_id: "3333333333333333", returns: "void" },
                { offer_id: "4444444444444444" }, { name: "no id" }, "junk"]
      stub_appa_hook("tool_call", { protocol: 1, decision: "deny_call", feedback: "audience too narrow",
                                    offers: offers, review: [{ offer_id: "0123456789abcdef", text: "approve?" }, "x"] })
      policy = client.tool_call(call, slack_tool).to_policy_decision
      expect([policy.action, policy.source, policy.reason]).to eq(%w[deny appa] + ["audience too narrow"])
      expect(policy.remedies.map(&:to_h)).to eq(
        [{ "kind" => "authority", "offer_id" => "0123456789abcdef", "hint" => "approve?" },
         { "kind" => "sanitizer", "name" => "redact-email", "offer_id" => "1111111111111111",
           "hint" => "drop addresses" },
         { "kind" => "subagent", "name" => "attest-schema", "offer_id" => "2222222222222222" },
         { "kind" => "subagent", "offer_id" => "3333333333333333" },
         { "kind" => "offer", "offer_id" => "4444444444444444" }]
      )
    end

    it "keeps offers whose optional fields are missing" do
      stub_appa_hook("tool_call", { protocol: 1, decision: "deny_call", feedback: "",
                                    offers: [{ offer_id: "a", input_sanitizer: {} }, { offer_id: "b", returns: {} }],
                                    review: [{ offer_id: "c" }] })
      expect(client.tool_call(call, slack_tool).remedies.map(&:to_h))
        .to eq([{ "kind" => "sanitizer", "offer_id" => "a" }, { "kind" => "subagent", "offer_id" => "b" }])
    end

    it "treats pass_control and refusals as not allowed" do
      stub_appa_hook("tool_call", { protocol: 1, decision: "pass_control" })
      expect(client.tool_call(call, slack_tool).action).to eq("pass_control")
      stub_appa_hook("tool_call", { protocol: 1, decision: "refuse", class: "undeclared_tool", detail: "no contract" },
                     status: 409)
      expect(client.tool_call(call, slack_tool).explanation).to eq("appa refused (undeclared_tool): no contract")
      stub_appa_hook("tool_call", { protocol: 1, decision: "ack" })
      expect(client.tool_call(call, slack_tool).explanation).to eq('appa answered "ack"')
    end

    it "fails closed on other statuses, timeouts and bad bodies in enforce mode" do
      stub_appa_hook("tool_call", { error: "tool is outside the kagent adapter's domain" }, status: 409)
      expect(client.tool_call(call, slack_tool).explanation).to eq("appa runtime unreachable")
      stub_appa_hook("tool_call", { protocol: 1, decision: "allow_call" }, status: 500)
      expect(client.tool_call(call, slack_tool).allowed?).to be(false)
      stub_request(:post, "#{SandboxHelpers::APPA_URL}/hook").to_timeout
      expect(client.tool_call(call, slack_tool).allowed?).to be(false)
      stub_appa_hook("tool_call", "not json")
      expect(client.tool_call(call, slack_tool).allowed?).to be(false)
      stub_appa_hook("tool_call", "[1,2]")
      expect(client.tool_call(call, slack_tool).allowed?).to be(false)
      stub_appa_hook("tool_call", { protocol: 1 })
      expect(client.tool_call(call, slack_tool).allowed?).to be(false)
      expect(log.string).to include("HTTP 409")
    end

    it "never blocks in observe mode but keeps the observed decision" do
      stub_appa_hook("tool_call", { protocol: 1, decision: "deny_call", feedback: "nope",
                                    offers: [{ offer_id: "a" }], review: [] })
      decision = observer.tool_call(call, slack_tool)
      expect(decision.allowed?).to be(true)
      expect(decision.explanation).to eq("observed: deny nope")
      expect(decision.remedies.first.kind).to eq("offer")
      expect(log.string).to include("observe mode: would deny")
      stub_request(:post, "#{SandboxHelpers::APPA_URL}/hook").to_raise(Errno::ECONNREFUSED)
      expect(observer.tool_call(call, slack_tool).allowed?).to be(true)
      stub_appa_hook("tool_call", { protocol: 1, decision: "allow_call" })
      expect(observer.tool_call(call, slack_tool).explanation).to eq("")
    end
  end

  describe "#tool_result" do
    it "repeats the call and reports the outcome in the status's one shape" do
      stub_appa_hook("tool_result", { protocol: 1, decision: "ack" })
      output = ok_output
      expect(client.tool_result(call, slack_tool, output)).to equal(output)
      base = { "tool" => "mcp:slack/post", "arguments" => { "channel" => "#ops" }, "call_id" => "call_1" }
      expect(sent("tool_result", base.merge("outcome" => { "status" => "success", "body" => "posted" })))
        .to have_been_made
      failed = Fleet::Contracts::ToolInvokeOutput.new(status: "error", content: "boom")
      client.tool_result(call, slack_tool, failed)
      expect(sent("tool_result", base.merge("outcome" => { "status" => "failure", "message" => "boom" })))
        .to have_been_made
      client.tool_result(call, slack_tool, Fleet::Contracts::ToolInvokeOutput.new(status: "timeout"))
      expect(sent("tool_result", base.merge("outcome" => { "status" => "failure", "message" => "timeout" })))
        .to have_been_made
      client.tool_result(call, slack_tool, Fleet::Contracts::ToolInvokeOutput.new(status: "unknown_outcome"))
      expect(sent("tool_result", base.merge("outcome" => { "status" => "indeterminate" }))).to have_been_made
    end

    it "keeps the output on context" do
      stub_appa_hook("tool_result", { protocol: 1, decision: "context", text: "note" })
      output = ok_output
      expect(client.tool_result(call, slack_tool, output)).to equal(output)
    end

    it "replaces the output on replace_output and deliver_value" do
      stub_appa_hook("tool_result", { protocol: 1, decision: "replace_output", output: "[redacted]" })
      replaced = client.tool_result(call, slack_tool, ok_output)
      expect(replaced.content).to eq("[redacted]")
      expect(replaced.total_bytes).to eq(10)
      expect(replaced.content_ref).to be_nil
      expect(replaced.status).to eq("ok")
      stub_appa_hook("tool_result", { protocol: 1, decision: "deliver_value", value: "42" })
      expect(client.tool_result(call, slack_tool, ok_output).content).to eq("42")
      stub_appa_hook("tool_result", { protocol: 1, decision: "replace_output" })
      expect(client.tool_result(call, slack_tool, ok_output).content).to eq("posted")
      stub_appa_hook("tool_result", { protocol: 1, decision: "deliver_value" })
      expect(client.tool_result(call, slack_tool, ok_output).content).to eq("posted")
    end

    it "blocks into a DENIED output on block, refuse, an unknown decision and an unreachable runtime" do
      stub_appa_hook("tool_result", { protocol: 1, decision: "block", reason: "withheld" })
      blocked = client.tool_result(call, slack_tool, ok_output)
      expect(blocked.status).to eq("denied")
      expect(blocked.content).to eq("")
      expect(blocked.decision.to_h).to include("action" => "deny", "source" => "appa", "reason" => "withheld")
      expect(blocked.exit_code).to eq(0)
      stub_appa_hook("tool_result", { protocol: 1, decision: "refuse", class: "trajectory", detail: "gone" },
                     status: 409)
      expect(client.tool_result(call, slack_tool, ok_output).decision.reason)
        .to eq("appa refused (trajectory): gone")
      stub_appa_hook("tool_result", { protocol: 1, decision: "allow_call" })
      expect(client.tool_result(call, slack_tool, ok_output).status).to eq("denied")
      stub_request(:post, "#{SandboxHelpers::APPA_URL}/hook").to_raise(Errno::ECONNREFUSED)
      expect(client.tool_result(call, slack_tool, ok_output).status).to eq("denied")
    end

    it "only observes in observe mode" do
      stub_appa_hook("tool_result", { protocol: 1, decision: "block", reason: "withheld" })
      output = ok_output
      expect(observer.tool_result(call, slack_tool, output)).to equal(output)
      expect(log.string).to include("block withheld")
    end
  end

  describe "turn events" do
    it "posts prompt and turn_end without caring about the body" do
      stub = stub_appa_hook("prompt", { protocol: 1, decision: "ack" })
      client.prompt(text: "hello")
      expect(sent("prompt", "text" => "hello")).to have_been_made
      expect(stub).to have_been_requested
      stub_appa_hook("turn_end", "")
      client.turn_end
      expect(sent("turn_end")).to have_been_made
    end
  end

  # The shapes the v0.38.1 runtime answered when driven by hand (ADR-0008 appendix).
  describe "#execute_remedy" do
    let(:remedy_tool) { Factories.tool_schema(name: "execute_remedy_plan", source: "appa", timeout_seconds: 5) }
    let(:remedy_call) { tool_call(id: "call_r", name: "execute_remedy_plan", arguments: { "offer_id" => "9cca4d3e" }) }
    let(:vouch) do
      { "tool" => "appa:execute_remedy_plan", "arguments" => { "offer_id" => "9cca4d3e" }, "call_id" => "call_r" }
    end
    let(:authorized) do
      "[appa] Authorized. Call the mcp:probe/deploy tool with exactly these arguments to run it: {\"v\":\"2\"}"
    end

    define_method(:mcp_url) { "#{SandboxHelpers::APPA_URL}/mcp" }

    define_method(:sse) do |id, result|
      "data: \nid: 0\nretry: 3000\n\ndata: #{JSON.generate({ jsonrpc: '2.0', id: id, result: result })}\nid: 1/0\n\n"
    end

    define_method(:stub_mcp) do |rpc, **response|
      stub_request(:post, mcp_url).with { |req| JSON.parse(req.body)["method"] == rpc }.to_return(**response)
    end

    define_method(:stub_session) do
      stub_mcp("initialize", status: 200, headers: { "Mcp-Session-Id" => "sess-1" },
                             body: sse(1, { protocolVersion: "2025-06-18", capabilities: { tools: {} } }))
      stub_mcp("notifications/initialized", status: 202, body: "")
    end

    it "vouches with the control tool, executes the offer on /mcp in the runtime's session, and reports it" do
      stub_appa_hook("tool_call", { protocol: 1, decision: "pass_control" })
      stub_appa_hook("tool_result", { protocol: 1, decision: "ack" })
      stub_session
      stub_mcp("tools/call", status: 200,
                             body: sse(2, { content: [{ type: "text", text: authorized }], isError: false }))

      output = client.execute_remedy(remedy_call, remedy_tool, timeout: 5)
      expect(output.status).to eq("ok")
      expect(output.content).to eq(
        "[appa] Authorized. Call the probe__deploy tool with exactly these arguments to run it: {\"v\":\"2\"}"
      )
      expect(output.total_bytes).to eq(output.content.bytesize)
      expect(sent("tool_call", vouch)).to have_been_made
      expect(sent("tool_result", vouch.merge("outcome" => { "status" => "success", "body" => output.content })))
        .to have_been_made
      call = a_request(:post, mcp_url).with do |req|
        body = JSON.parse(req.body)
        body["method"] == "tools/call" && req.headers["Mcp-Session-Id"] == "sess-1" &&
          body["params"] == { "name" => "execute_remedy_plan", "arguments" => { "offer_id" => "9cca4d3e" } }
      end
      expect(call).to have_been_made
      expect(log.string).to include("appa remedy 9cca4d3e (call_r): ok")
    end

    it "reports an error reply as a failure, and reads plain JSON answers without a session" do
      stub_appa_hook("tool_call", { protocol: 1, decision: "pass_control" })
      stub_appa_hook("tool_result", { protocol: 1, decision: "ack" })
      stub_mcp("initialize", status: 200, body: JSON.generate({ jsonrpc: "2.0", id: 1, result: {} }))
      stub_mcp("notifications/initialized", status: 202, body: "")
      denied = "[appa] authority fleet-approval denied this plan."
      stub_mcp("tools/call", status: 200,
                             body: JSON.generate({ jsonrpc: "2.0", id: 2,
                                                   result: { content: [{ type: "text", text: denied },
                                                                       { type: "image" }, "junk"], isError: true } }))

      output = client.execute_remedy(remedy_call, remedy_tool, timeout: 5)
      expect([output.status, output.content]).to eq(["error", denied])
      expect(sent("tool_result", vouch.merge("outcome" => { "status" => "failure", "message" => denied })))
        .to have_been_made
    end

    it "turns JSON-RPC errors, missing answers and refused sessions into errors" do
      stub_appa_hook("tool_call", { protocol: 1, decision: "pass_control" })
      stub_appa_hook("tool_result", { protocol: 1, decision: "ack" })
      stub_session
      gone = JSON.generate({ id: 2, error: { message: "no live offer" } })
      stub_mcp("tools/call", status: 200, body: "data: not json\n\ndata: #{gone}\n")
      expect(client.execute_remedy(remedy_call, remedy_tool, timeout: 5).content)
        .to eq("appa remedy failed: no live offer")
      stub_mcp("tools/call", status: 200, body: JSON.generate({ id: 2, error: "bad" }))
      expect(client.execute_remedy(remedy_call, remedy_tool, timeout: 5).content).to eq("appa remedy failed: bad")
      stub_mcp("tools/call", status: 200, body: JSON.generate({ id: 2, result: "odd" }))
      expect(client.execute_remedy(remedy_call, remedy_tool, timeout: 5).to_h).to include("status" => "ok",
                                                                                          "content" => "")
      stub_mcp("tools/call", status: 200, body: sse(7, {}))
      expect(client.execute_remedy(remedy_call, remedy_tool, timeout: 5).content)
        .to eq("appa runtime gave no remedy answer: HTTP 200")
      stub_mcp("tools/call", status: 500, body: "")
      expect(client.execute_remedy(remedy_call, remedy_tool, timeout: 5).content)
        .to eq("appa runtime gave no remedy answer: HTTP 500")
      stub_mcp("initialize", status: 403, body: "")
      expect(client.execute_remedy(remedy_call, remedy_tool, timeout: 5).to_h)
        .to include("status" => "error", "content" => "appa runtime refused the remedy session: HTTP 403")
      stub_request(:post, mcp_url).to_raise(Errno::ECONNREFUSED)
      expect(client.execute_remedy(remedy_call, remedy_tool, timeout: 5).content)
        .to start_with("appa runtime unreachable: Errno::ECONNREFUSED")
    end

    it "returns the runtime's answer to a vouch it does not grant, and fails closed when it is unreachable" do
      stub_appa_hook("tool_call", { protocol: 1, decision: "deny_call",
                                    feedback: "[appa] this offer no longer stands; re-propose the call", offers: [] })
      denied = client.execute_remedy(remedy_call, remedy_tool, timeout: 5)
      expect([denied.status,
              denied.content]).to eq(["denied", "[appa] this offer no longer stands; re-propose the call"])
      expect(denied.decision.source).to eq("appa")
      stub_request(:post, "#{SandboxHelpers::APPA_URL}/hook").to_raise(Errno::ECONNREFUSED)
      expect(client.execute_remedy(remedy_call, remedy_tool, timeout: 5).to_h)
        .to include("status" => "error", "content" => "appa runtime unreachable")
      expect(a_request(:post, mcp_url)).not_to have_been_made
    end
  end

  it "spells raw tool names back for the model in feedback, replacements and blocks" do
    stub_appa_hook("tool_call", { protocol: 1, decision: "deny_call", offers: [],
                                  feedback: "Blocked: mcp:probe/fetch; appa:execute_remedy_plan(offer_id: \"x\")" })
    expect(client.tool_call(call, slack_tool).explanation)
      .to eq("Blocked: probe__fetch; execute_remedy_plan(offer_id: \"x\")")
    stub_appa_hook("tool_result", { protocol: 1, decision: "replace_output", output: "see builtin:read_more" })
    expect(client.tool_result(call, slack_tool, ok_output).content).to eq("see read_more")
    stub_appa_hook("tool_result", { protocol: 1, decision: "block", reason: "mcp:scripts/echo withheld" })
    expect(client.tool_result(call, slack_tool, ok_output).decision.reason).to eq("scripts__echo withheld")
  end

  it "delivers an admitted value as it crossed: a JSON string unwrapped, anything else as JSON text" do
    stub_appa_hook("tool_result", { protocol: 1, decision: "deliver_value",
                                    value: "\"key [redacted-secret]\"" })
    expect(client.tool_result(call, slack_tool, ok_output).content).to eq("key [redacted-secret]")
    stub_appa_hook("tool_result", { protocol: 1, decision: "deliver_value", value: "{\"a\":1}" })
    expect(client.tool_result(call, slack_tool, ok_output).content).to eq("{\"a\":1}")
    stub_appa_hook("tool_result", { protocol: 1, decision: "deliver_value", value: "not json" })
    expect(client.tool_result(call, slack_tool, ok_output).content).to eq("not json")
  end

  it "uses TLS for https runtime urls" do
    secure = described_class.new(url: "https://appa.local", enforcement: "observe", session_id: "s", logger: logger)
    stub_request(:post, "https://appa.local/hook").to_return(status: 200, body: "{}")
    secure.prompt(text: "x")
    expect(a_request(:post, "https://appa.local/hook")).to have_been_made
  end
end

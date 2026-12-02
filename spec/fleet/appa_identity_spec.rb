# typed: false
# frozen_string_literal: true

require "fleet/appa_identity"
require "support/factories"

RSpec.describe Fleet::AppaIdentity do
  let(:mcp) { Factories.tool_schema(name: "loki__query", server: "loki") }
  let(:script) { Factories.tool_schema(name: "scripts__crash_signature", source: "scripts", server: "scripts") }
  let(:builtin) { Factories.tool_schema(name: "ask_human", source: "builtin") }

  it "spells tools in the kagent adapter's raw and canonical forms" do
    expect([mcp, script, builtin].map { |t| described_class.raw(t) })
      .to eq(%w[mcp:loki/query mcp:scripts/crash_signature builtin:ask_human])
    expect([mcp, script, builtin].map { |t| described_class.canonical(t) })
      .to eq(%w[mcp/loki/query mcp/scripts/crash_signature host/kagent/ask_human])
  end

  it "spells the runtime's remedy tool by its reserved raw name" do
    remedy = Factories.tool_schema(name: "execute_remedy_plan", source: "appa")
    expect(described_class.raw(remedy)).to eq("appa:execute_remedy_plan")
  end

  it "spells runtime text back into the tool names the model knows" do
    text = "Blocked: mcp:probe/fetch cannot run; `mcp:scripts/echo.v2` and builtin:post_message too.\n    " \
           "appa:execute_remedy_plan(offer_id: \"8f73\")"
    expect(described_class.for_model(text))
      .to eq("Blocked: probe__fetch cannot run; `scripts__echo.v2` and post_message too.\n    " \
             "execute_remedy_plan(offer_id: \"8f73\")")
    expect(described_class.for_model("no tools here")).to eq("no tools here")
  end

  it "points authorities at the sandbox relay on loopback" do
    expect(described_class::RELAY_URL).to eq("http://127.0.0.1:18788/appa/authority")
  end

  it "maps a canonical id back to the Fleet tool name" do
    expect(described_class.fleet_name("mcp/loki/query")).to eq("loki__query")
    expect(described_class.fleet_name("host/kagent/shell")).to eq("shell")
    expect(described_class.fleet_name("host/claude-code/Bash")).to be_nil
    expect(described_class.fleet_name("agent/ns/x")).to be_nil
    expect(described_class.fleet_name("mcp/loki")).to be_nil
    expect(described_class.fleet_name("mcp/loki/")).to be_nil
  end

  it "mints run tokens and reads back only correctly signed ones" do
    token = described_class.run_token("s3cret", "run_abc")
    expect(token).to start_with("run_abc.")
    expect(described_class.run_from_token("s3cret", token)).to eq("run_abc")
    expect(described_class.run_from_token("other", token)).to be_nil
    expect(described_class.run_from_token("s3cret", "run_abc.deadbeef")).to be_nil
    expect(described_class.run_from_token("s3cret", "no-dot")).to be_nil
    expect(described_class.run_from_token("s3cret", "run_abc.")).to be_nil
  end
end

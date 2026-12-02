# typed: false
# frozen_string_literal: true

require "fleet/workflows"
require_relative "../../support/factories"

RSpec.describe Fleet::Workflows::TokenEstimate do
  let(:call) { Fleet::Contracts::ToolCall.new(id: "c1", name: "loki__query", arguments: { "q" => "x" }) }

  it "counts four characters per token, rounding up" do
    expect(described_class.text("")).to eq(0)
    expect(described_class.text("abcde")).to eq(2)
    expect(described_class.text("a" * 400)).to eq(100)
  end

  it "counts tool calls and tool schemas as their JSON and nothing when empty" do
    expect(described_class.calls([])).to eq(0)
    expect(described_class.calls([call])).to eq(described_class.text(JSON.generate([call.to_h])))
    expect(described_class.tools([])).to eq(0)
    schema = Factories.tool_schema
    json = JSON.generate([[schema.name, schema.description, schema.input_schema]])
    expect(described_class.tools([schema])).to eq(described_class.text(json))
  end

  it "estimates a transcript entry from its content and calls" do
    entry = Fleet::Workflows::Payloads::TranscriptEntry.new(id: "e", role: "assistant", content: "a" * 8,
                                                            tool_calls: [call])
    expect(described_class.entry(entry)).to eq(2 + described_class.calls([call]))
  end
end

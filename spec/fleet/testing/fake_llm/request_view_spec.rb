# typed: false
# frozen_string_literal: true

require "fleet/testing/fake_llm"

RSpec.describe Fleet::Testing::FakeLLM::RequestView do
  describe "Anthropic bodies" do
    subject(:view) do
      described_class.new("anthropic", "model" => "claude-sonnet-4-5",
                                       "system" => [{ "type" => "text", "text" => "be brief" }], "messages" => [
                                         "not a message",
                                         { "role" => "user", "content" => "first" },
                                         { "role" => "assistant", "content" => [
                                           { "type" => "text", "text" => "calling" },
                                           { "type" => "tool_use", "id" => "t1", "name" => "scripts__echo" }
                                         ] },
                                         { "role" => "user", "content" => [
                                           { "type" => "tool_result", "tool_use_id" => "t1",
                                             "content" => [{ "type" => "text", "text" => "echoed" }] },
                                           { "type" => "image" },
                                           { "type" => "text", "text" => "go on" }
                                         ] }
                                       ])
    end

    it "reads model, last message text, and the last tool result with its tool" do
      expect(view.model).to eq("claude-sonnet-4-5")
      expect(view.messages.size).to eq(3)
      expect(view.last_message_text).to eq("echoed\ngo on")
      expect(view.text).to eq("be brief\nfirst\ncalling\nechoed\ngo on")
      expect(view.last_tool_result.serialize).to eq("tool" => "scripts__echo", "content" => "echoed")
    end

    it "copes with missing pieces" do
      bare = described_class.new("anthropic", "model" => 1, "messages" => "x")
      expect([bare.model, bare.messages, bare.last_message_text, bare.last_tool_result,
              bare.text]).to eq([nil, [], nil, nil, ""])
      odd = described_class.new("anthropic", "messages" => [{ "content" => nil }])
      expect(odd.last_message_text).to eq("")
      expect(odd.last_tool_result).to be_nil
    end
  end

  describe "OpenAI bodies" do
    subject(:view) do
      described_class.new("openai", "model" => "triton-llama", "messages" => [
                            { "role" => "assistant", "content" => nil,
                              "tool_calls" => [{ "id" => "c1", "function" => { "name" => "scripts__echo" } }] },
                            { "role" => "tool", "tool_call_id" => "c1", "content" => "echoed" },
                            { "role" => "user", "content" => [{ "type" => "text", "text" => "next" }] }
                          ])
    end

    it "reads the tool result and the last message" do
      expect(view.last_tool_result.serialize).to eq("tool" => "scripts__echo", "content" => "echoed")
      expect(view.last_message_text).to eq("next")
    end

    it "leaves the tool unknown when no call declared the id" do
      lone = described_class.new("openai",
                                 "messages" => [{ "role" => "tool", "tool_call_id" => "zz", "content" => "r" }])
      expect([lone.last_tool_result.tool, lone.last_tool_result.content]).to eq([nil, "r"])
    end
  end

  describe "Bedrock Converse bodies" do
    let(:point) { { "cachePoint" => { "type" => "default" } } }
    let(:view) do
      described_class.new("bedrock", {
                            "system" => [{ "text" => "sys" }, point],
                            "messages" => [
                              { "role" => "user", "content" => [{ "text" => "Trigger source: api" }, point] },
                              { "role" => "assistant", "content" => [
                                { "toolUse" => { "toolUseId" => "tu1", "name" => "scripts__echo", "input" => {} } }
                              ] },
                              { "role" => "user", "content" => [
                                { "toolResult" => { "toolUseId" => "tu1", "content" => [{ "text" => "ECHO" }] } },
                                point, { "text" => "Run context" }
                              ] }
                            ]
                          }, "anthropic.claude-haiku-4-5-20251001-v1:0")
    end

    it "reads the model from the path, text blocks, and tool results by toolUseId" do
      expect(view.model).to eq("anthropic.claude-haiku-4-5-20251001-v1:0")
      expect(view.text).to eq("sys\nTrigger source: api\nECHO\nRun context")
      expect(view.last_message_text).to eq("ECHO\nRun context")
      expect(view.last_tool_result.serialize).to eq("tool" => "scripts__echo", "content" => "ECHO")
    end

    it "ignores blocks it does not know" do
      odd = described_class.new("bedrock", "messages" => [{ "role" => "user", "content" => [{ "image" => {} }] }])
      expect([odd.text, odd.last_tool_result, odd.model]).to eq(["", nil, nil])
    end
  end
end

# typed: false
# frozen_string_literal: true

require "fleet/testing/fake_llm"

RSpec.describe Fleet::Testing::FakeLLM::Renderer do
  define_method(:response) do |raw|
    Fleet::Testing::FakeLLM::Response.parse(raw, 0)
  end

  let(:tool_turn) do
    response("text" => "", "tool_calls" => [{ "name" => "scripts__echo", "arguments" => { "a" => 1 } },
                                            { "name" => "finish", "id" => "fixed" }],
             "usage" => { "input_tokens" => 100, "output_tokens" => 20, "cache_read_tokens" => 900,
                          "cache_creation_tokens" => 50 })
  end

  describe "Anthropic" do
    it "renders tool_use blocks, a tool_use stop reason, and cache usage" do
      body = described_class.success("anthropic", tool_turn, model: "claude-sonnet-4-5", seq: 3)
      expect(body["content"]).to eq([
                                      { "type" => "tool_use", "id" => "toolu_fake_3_0", "name" => "scripts__echo",
                                        "input" => { "a" => 1 } },
                                      { "type" => "tool_use", "id" => "fixed", "name" => "finish", "input" => {} }
                                    ])
      expect(body["stop_reason"]).to eq("tool_use")
      expect(body["usage"]).to eq("input_tokens" => 100, "output_tokens" => 20, "cache_read_input_tokens" => 900,
                                  "cache_creation_input_tokens" => 50)
    end

    it "renders a text answer, keeping an empty text block when there is nothing else" do
      expect(described_class.success("anthropic", response("text" => "done"), model: nil, seq: 1))
        .to include("content" => [{ "type" => "text", "text" => "done" }], "stop_reason" => "end_turn", "model" => "")
      expect(described_class.success("anthropic", response("stop_reason" => "max_tokens"), model: "m", seq: 1))
        .to include("content" => [{ "type" => "text", "text" => "" }], "stop_reason" => "max_tokens")
    end

    it "renders errors in the Anthropic shape" do
      expect(described_class.error("anthropic", type: "overloaded_error", message: "busy"))
        .to eq("type" => "error", "error" => { "type" => "overloaded_error", "message" => "busy" })
    end
  end

  describe "Bedrock Converse" do
    it "renders toolUse blocks, a tool_use stop reason, and cache usage outside inputTokens" do
      body = described_class.success("bedrock", tool_turn, model: nil, seq: 4)
      expect(body.dig("output", "message", "content")).to eq(
        [{ "toolUse" => { "toolUseId" => "tooluse_fake_4_0", "name" => "scripts__echo", "input" => { "a" => 1 } } },
         { "toolUse" => { "toolUseId" => "fixed", "name" => "finish", "input" => {} } }]
      )
      expect(body["stopReason"]).to eq("tool_use")
      expect(body["usage"]).to eq("inputTokens" => 100, "outputTokens" => 20, "totalTokens" => 1_070,
                                  "cacheReadInputTokens" => 900, "cacheWriteInputTokens" => 50)
    end

    it "renders a text answer and errors in the Converse shape" do
      body = described_class.success("bedrock", response("text" => "done", "stop_reason" => "max_tokens"),
                                     model: nil, seq: 1)
      expect(body.dig("output", "message", "content")).to eq([{ "text" => "done" }])
      expect(body["stopReason"]).to eq("max_tokens")
      expect(described_class.success("bedrock", response("text" => "x"), model: nil, seq: 1)["stopReason"])
        .to eq("end_turn")
      expect(described_class.error("bedrock", type: "ThrottlingException", message: "slow down"))
        .to eq("message" => "slow down", "__type" => "ThrottlingException")
    end
  end

  describe "OpenAI" do
    it "renders tool_calls with JSON arguments and cached tokens inside prompt_tokens" do
      body = described_class.success("openai", tool_turn, model: "triton", seq: 2)
      choice = body["choices"].first
      expect(choice["message"]).to eq(
        "role" => "assistant", "content" => nil,
        "tool_calls" => [
          { "id" => "call_fake_2_0", "type" => "function",
            "function" => { "name" => "scripts__echo", "arguments" => '{"a":1}' } },
          { "id" => "fixed", "type" => "function", "function" => { "name" => "finish", "arguments" => "{}" } }
        ]
      )
      expect(choice["finish_reason"]).to eq("tool_calls")
      expect(body["usage"]).to eq("prompt_tokens" => 1050, "completion_tokens" => 20, "total_tokens" => 1070,
                                  "prompt_tokens_details" => { "cached_tokens" => 900, "cache_write_tokens" => 50 })
    end

    it "renders a plain answer and errors" do
      choice = described_class.success("openai", response("text" => "done"), model: nil, seq: 1)["choices"].first
      expect(choice).to eq("index" => 0, "message" => { "role" => "assistant", "content" => "done" },
                           "finish_reason" => "stop")
      overridden = described_class.success("openai", response("stop_reason" => "length"), model: "m", seq: 1)
      expect(overridden["choices"].first["finish_reason"]).to eq("length")
      expect(described_class.error("openai", type: "server_error", message: "boom"))
        .to eq("error" => { "message" => "boom", "type" => "server_error", "code" => nil })
    end
  end

  it "lists models for both providers' parsers" do
    body = described_class.models(%w[a b], created_at: 0)
    expect(body["data"].first).to include("id" => "a", "created_at" => "1970-01-01T00:00:00Z", "created" => 0)
    expect(body.slice("first_id", "last_id",
                      "has_more")).to eq("first_id" => "a", "last_id" => "b", "has_more" => false)
  end
end

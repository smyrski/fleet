# typed: false
# frozen_string_literal: true

require "json"
require "aws-eventstream"
require "fleet/testing/fake_llm"

RSpec.describe Fleet::Testing::FakeLLM::StreamRenderer do
  define_method(:response) do |raw|
    Fleet::Testing::FakeLLM::Response.parse(raw, 0)
  end

  define_method(:view) do |api, body = {}|
    Fleet::Testing::FakeLLM::RequestView.new(api, { "model" => "m" }.merge(body))
  end

  # [event, data] per SSE frame (event is nil for OpenAI's data-only frames).
  define_method(:sse) do |stream|
    stream.frames.map do |frame|
      event = frame[/\Aevent: (.+)$/, 1]
      data = frame[/^data: (.+)$/, 1]
      [event, data == "[DONE]" ? data : JSON.parse(data)]
    end
  end

  define_method(:events) do |stream|
    decoder = Aws::EventStream::Decoder.new
    stream.frames.map do |frame|
      message, = decoder.decode_chunk(frame)
      [message.headers[":event-type"].value, JSON.parse(message.payload.read)]
    end
  end

  let(:tool_turn) do
    response("text" => "Look", "tool_calls" => [{ "name" => "echo", "arguments" => { "text" => "abc" } }],
             "usage" => { "input_tokens" => 7, "output_tokens" => 3, "cache_read_tokens" => 2,
                          "cache_creation_tokens" => 1 },
             "stream" => { "chunk_chars" => 3 })
  end

  describe "Anthropic" do
    it "emits the Messages event sequence with text and tool_use blocks" do
      stream = described_class.render(view("anthropic"), tool_turn, seq: 4)
      expect(stream.content_type).to eq("text/event-stream; charset=utf-8")
      expect(stream.pause_at).to be_nil
      frames = sse(stream)
      expect(frames.map(&:first)).to eq(%w[message_start ping content_block_start content_block_delta
                                           content_block_delta content_block_stop content_block_start
                                           content_block_delta content_block_delta content_block_delta
                                           content_block_delta content_block_delta content_block_stop
                                           message_delta message_stop])
      expect(frames.all? { |event, data| data["type"] == event }).to be(true)
      expect(frames[0].last["message"]).to include("id" => "msg_fake_4", "model" => "m",
                                                   "usage" => { "input_tokens" => 7,
                                                                "cache_creation_input_tokens" => 1,
                                                                "cache_read_input_tokens" => 2,
                                                                "output_tokens" => 1 })
      expect(frames[3..4].map { |_, d| d["delta"]["text"] }).to eq(%w[Loo k])
      expect(frames[6].last).to include("index" => 1, "content_block" => { "type" => "tool_use",
                                                                           "id" => "toolu_fake_4_0",
                                                                           "name" => "echo", "input" => {} })
      expect(frames[7..11].map { |_, d| d["delta"]["partial_json"] }.join).to eq('{"text":"abc"}')
      expect(frames[13].last).to include("delta" => { "stop_reason" => "tool_use", "stop_sequence" => nil },
                                         "usage" => { "output_tokens" => 3 })
    end

    it "leaves out an empty text block beside tool calls and keeps it for an empty answer" do
      tools_only = response("tool_calls" => [{ "name" => "finish", "id" => "f" }],
                            "stream" => { "pause_after_chars" => 5, "pause_gate" => "g" })
      stream = described_class.render(view("anthropic"), tools_only, seq: 1)
      expect(sse(stream).map(&:first)).to eq(%w[message_start ping content_block_start content_block_delta
                                                content_block_stop message_delta message_stop])
      expect(sse(stream)[2].last).to include("index" => 0)
      expect(stream.pause_at).to eq(2)

      empty = described_class.render(view("anthropic"), response("stop_reason" => "max_tokens"), seq: 1)
      expect(sse(empty).map(&:first)).to eq(%w[message_start ping content_block_start content_block_stop
                                               message_delta message_stop])
      expect(sse(empty)[4].last["delta"]["stop_reason"]).to eq("max_tokens")
    end

    it "marks the pause after the given number of text characters" do
      paused = response("text" => "abcdefgh", "stream" => { "chunk_chars" => 3, "pause_after_chars" => 4,
                                                            "pause_gate" => "g" })
      stream = described_class.render(view("anthropic"), paused, seq: 1)
      texts = sse(stream).map { |_, d| d.dig("delta", "text") }
      expect(texts.compact).to eq(%w[abc d efg h])
      expect(texts[stream.pause_at - 1]).to eq("d")

      at_start = response("text" => "ab", "stream" => { "pause_after_chars" => 0, "pause_gate" => "g" })
      expect(described_class.render(view("anthropic"), at_start, seq: 1).pause_at).to eq(3)
      past_end = response("text" => "ab", "stream" => { "pause_after_chars" => 99, "pause_gate" => "g" })
      expect(described_class.render(view("anthropic"), past_end, seq: 1).pause_at).to eq(4)
    end
  end

  describe "OpenAI" do
    it "emits chat.completion.chunk deltas, finish_reason, usage, and [DONE]" do
      body = { "stream" => true, "stream_options" => { "include_usage" => true } }
      frames = sse(described_class.render(view("openai", body), tool_turn, seq: 2))
      expect(frames.map(&:first).uniq).to eq([nil])
      chunks = frames.map(&:last)
      expect(chunks.last).to eq("[DONE]")
      expect(chunks[0]).to include("id" => "chatcmpl-fake-2", "object" => "chat.completion.chunk", "model" => "m")
      deltas = chunks[0..-3].map { |c| c["choices"].first["delta"] }
      expect(deltas[0]).to eq("role" => "assistant", "content" => "")
      expect(deltas[1..2].map { |d| d["content"] }).to eq(%w[Loo k])
      expect(deltas[3]).to eq("tool_calls" => [{ "index" => 0, "id" => "call_fake_2_0", "type" => "function",
                                                 "function" => { "name" => "echo", "arguments" => "" } }])
      expect(deltas[4..8].map { |d| d["tool_calls"].first.dig("function", "arguments") }.join)
        .to eq('{"text":"abc"}')
      expect(chunks[-3]["choices"].first).to eq("index" => 0, "delta" => {}, "finish_reason" => "tool_calls")
      expect(chunks[-2]).to include("choices" => [],
                                    "usage" => Fleet::Testing::FakeLLM::Renderer.openai_usage(tool_turn.usage))
    end

    it "sends no usage chunk unless stream_options.include_usage is set" do
      [{}, { "stream_options" => "yes" }, { "stream_options" => { "include_usage" => false } }].each do |body|
        chunks = sse(described_class.render(view("openai", body), response("text" => "hi"), seq: 1)).map(&:last)
        expect(chunks[-2]["choices"].first["finish_reason"]).to eq("stop")
        expect(chunks.none? { |c| c.is_a?(Hash) && c.key?("usage") }).to be(true)
      end
    end
  end

  describe "Bedrock" do
    it "emits ConverseStream events as AWS event-stream messages" do
      stream = described_class.render(view("bedrock"), tool_turn, seq: 5)
      expect(stream.content_type).to eq("application/vnd.amazon.eventstream")
      decoded = events(stream)
      expect(decoded.map(&:first)).to eq(%w[messageStart contentBlockDelta contentBlockDelta contentBlockStop
                                            contentBlockStart contentBlockDelta contentBlockDelta contentBlockDelta
                                            contentBlockDelta contentBlockDelta contentBlockStop messageStop
                                            metadata])
      expect(decoded[0].last).to eq("role" => "assistant")
      expect(decoded[1].last).to eq("contentBlockIndex" => 0, "delta" => { "text" => "Loo" })
      expect(decoded[4].last).to eq("contentBlockIndex" => 1,
                                    "start" => { "toolUse" => { "toolUseId" => "tooluse_fake_5_0", "name" => "echo" } })
      expect(decoded[5..9].map { |_, e| e.dig("delta", "toolUse", "input") }.join).to eq('{"text":"abc"}')
      expect(decoded[11].last).to eq("stopReason" => "tool_use")
      expect(decoded[12].last).to eq("usage" => Fleet::Testing::FakeLLM::Renderer.converse_usage(tool_turn.usage),
                                     "metrics" => { "latencyMs" => 0 })
    end

    it "streams a tool-only turn without a text block and an empty answer with one" do
      tools_only = response("tool_calls" => [{ "name" => "finish", "id" => "f" }])
      expect(events(described_class.render(view("bedrock"), tools_only, seq: 1)).map(&:first))
        .to eq(%w[messageStart contentBlockStart contentBlockDelta contentBlockStop messageStop metadata])
      empty = events(described_class.render(view("bedrock"), response({}), seq: 1))
      expect(empty.map(&:first)).to eq(%w[messageStart contentBlockStop messageStop metadata])
      expect(empty[2].last).to eq("stopReason" => "end_turn")
    end
  end
end

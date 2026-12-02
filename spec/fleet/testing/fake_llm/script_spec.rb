# typed: false
# frozen_string_literal: true

require "tmpdir"
require "fleet/testing/fake_llm"

RSpec.describe Fleet::Testing::FakeLLM::Script do
  let(:script_error) { Fleet::Testing::FakeLLM::ScriptError }

  define_method(:view) do |api, body|
    Fleet::Testing::FakeLLM::RequestView.new(api, body)
  end

  # A script whose one tool call takes an argument captured from the last tool result.
  define_method(:capture) do |spec|
    { "responses" => [{ "tool_calls" => [{ "name" => "t", "arguments" => { "id" => spec } }] }] }
  end

  describe "captured arguments" do
    it "fills each from the last tool result, by occurrence, leaving other arguments and calls alone" do
      script = described_class.parse(capture("from_tool_result" => "id=(\\w+)"))
      response = script.responses.first
      expect(response.resolve("id=a id=b").tool_calls.first.arguments).to eq("id" => "a")
      second = described_class.parse(capture("from_tool_result" => "id=\\w+", "occurrence" => 2)).responses.first
      expect(second.resolve("id=a id=b").tool_calls.first.arguments).to eq("id" => "id=b")
      plain = described_class.parse("responses" => [{ "tool_calls" => [{ "name" => "t",
                                                                         "arguments" => { "a" => 1 } }] }])
      expect(plain.responses.first.resolve(nil).tool_calls.first.arguments).to eq("a" => 1)
      expect do
        response.resolve(nil)
      end.to raise_error(script_error, /\At: from_tool_result .+ \(occurrence 1\) matches nothing/)
    end
  end

  describe ".parse" do
    it "parses every documented field" do
      script = described_class.parse(
        "name" => "triage",
        "responses" => [
          { "match" => { "last_message" => "alert", "tool_result" => "ok", "tool" => "scripts__echo",
                         "api" => "anthropic", "model" => "claude-sonnet-4-5" },
            "text" => "looking", "tool_calls" => [{ "name" => "scripts__echo", "arguments" => { "text" => "hi" },
                                                    "id" => "toolu_1" }],
            "usage" => { "input_tokens" => 1, "output_tokens" => 2, "cache_read_tokens" => 3,
                         "cache_creation_tokens" => 4 },
            "stop_reason" => "tool_use", "hold" => "gate", "repeat" => true },
          { "error" => { "status" => 529, "type" => "overloaded_error", "message" => "busy" } },
          { "error" => { "status" => 500 } }
        ]
      )
      first, second, third = script.responses
      expect(script.name).to eq("triage")
      expect(first.match.tool).to eq("scripts__echo")
      expect(first.tool_calls.first.serialize).to eq("name" => "scripts__echo", "arguments" => { "text" => "hi" },
                                                     "id" => "toolu_1")
      expect(first.usage.serialize).to eq("input_tokens" => 1, "output_tokens" => 2, "cache_read_tokens" => 3,
                                          "cache_creation_tokens" => 4)
      expect([first.stop_reason, first.hold, first.repeat]).to eq(["tool_use", "gate", true])
      expect(second.error.serialize).to eq("status" => 529, "type" => "overloaded_error", "message" => "busy")
      expect(third.error.serialize).to eq("status" => 500, "type" => "api_error", "message" => "scripted error")
    end

    it "fills in defaults" do
      script = described_class.parse(responses: [{ tool_calls: [{ name: "finish" }] }])
      response = script.responses.first
      expect(script.name).to eq("unnamed")
      expect([response.text, response.repeat, response.error, response.hold]).to eq(["", false, nil, nil])
      expect(response.tool_calls.first.arguments).to eq({})
      expect(response.usage.input_tokens).to eq(10)
      expect(described_class.parse({}).responses).to eq([])
    end

    it "rejects malformed fixtures with a pointed message" do
      {
        [] => "script must be a mapping",
        { "x" => 1 } => "script: unknown keys x",
        { "responses" => {} } => "responses must be a list",
        { "name" => 1 } => "name must be a string",
        { "responses" => [{ "tool_calls" => "x" }] } => "responses[0].tool_calls must be a list",
        { "responses" => [{ "tool_calls" => [{ "name" => "" }] }] } => "tool_calls[].name must be a non-empty string",
        { "responses" => [{ "usage" => { "input_tokens" => -1 } }] } => "usage.input_tokens must be a non-negative",
        { "responses" => [{ "usage" => { "tokens" => 1 } }] } => "usage: unknown keys tokens",
        { "responses" => [{ "error" => { "status" => 200 } }] } => "error.status must be an HTTP status",
        { "responses" => [{ "error" => { "status" => "500" } }] } => "error.status must be an HTTP status",
        { "responses" => [{ "match" => { "last_message" => 1 } }] } => "match.last_message must be a string",
        { "responses" => ["text"] } => "responses[0] must be a mapping",
        capture("from_tool_result" => 1) => "from_tool_result must be a regular expression string",
        capture("from_tool_result" => "(") => "from_tool_result is not a regular expression",
        capture("from_tool_result" => "x", "occurrence" => 0) => "occurrence must be a positive integer",
        capture("from_tool_result" => "x", "occurrence" => "1") => "occurrence must be a positive integer",
        capture("from_tool_result" => "x", "nth" => 1) => "tool_calls[].arguments: unknown keys nth"
      }.each do |raw, message|
        expect { described_class.parse(raw) }.to raise_error(script_error, /#{Regexp.escape(message)}/)
      end
    end
  end

  describe ".load_file" do
    it "loads YAML and JSON fixtures and reports syntax errors" do
      Dir.mktmpdir do |dir|
        yaml = File.join(dir, "a.yaml")
        File.write(yaml, "name: a\nresponses:\n  - text: hi\n")
        json = File.join(dir, "b.json")
        File.write(json, '{"name": "b", "responses": [{"text": "yo"}]}')
        broken = File.join(dir, "c.yaml")
        File.write(broken, "responses: [\n")
        expect(described_class.load_file(yaml).responses.first.text).to eq("hi")
        expect(described_class.load_file(json).name).to eq("b")
        expect { described_class.load_file(broken) }.to raise_error(script_error, /c\.yaml/)
      end
    end
  end

  describe Fleet::Testing::FakeLLM::Match do
    let(:anthropic) do
      view("anthropic", "model" => "claude-sonnet-4-5", "messages" => [
             { "role" => "assistant",
               "content" => [{ "type" => "tool_use", "id" => "t1", "name" => "scripts__echo" }] },
             { "role" => "user",
               "content" => [{ "type" => "tool_result", "tool_use_id" => "t1", "content" => "ok 42" }] }
           ])
    end

    it "matches when every set key holds" do
      expect(described_class.new.matches?(anthropic)).to be(true)
      expect(described_class.parse("tool_result" => "42", "tool" => "scripts__echo", "api" => "anthropic",
                                   "model" => "claude-sonnet-4-5", "last_message" => "ok",
                                   "contains" => "ok 42").matches?(anthropic))
        .to be(true)
    end

    it "fails on any key that does not hold" do
      %w[contains last_message tool_result].each do |key|
        expect(described_class.parse(key => "nope").matches?(anthropic)).to be(false)
      end
      expect(described_class.parse("tool" => "other").matches?(anthropic)).to be(false)
      expect(described_class.parse("api" => "openai").matches?(anthropic)).to be(false)
    end

    it "fails substring keys when the request has nothing to match" do
      empty = view("openai", "messages" => [])
      expect(described_class.parse("last_message" => "x").matches?(empty)).to be(false)
      expect(described_class.parse("tool_result" => "x").matches?(empty)).to be(false)
    end
  end

  describe Fleet::Testing::FakeLLM::StreamOptions do
    let(:script_error) { Fleet::Testing::FakeLLM::ScriptError }

    it "defaults to 16-character chunks, no delay and no pause, and parses every key" do
      defaults = described_class.parse(nil)
      expect([defaults.chunk_chars, defaults.delay_ms, defaults.pause_after_chars, defaults.pause_gate])
        .to eq([16, 0, nil, nil])
      parsed = described_class.parse(chunk_chars: 4, delay_ms: 10, pause_after_chars: 0, pause_gate: "mid")
      expect([parsed.chunk_chars, parsed.delay_ms, parsed.pause_after_chars, parsed.pause_gate])
        .to eq([4, 10, 0, "mid"])
    end

    it "rides along on a response and through resolve" do
      response = Fleet::Testing::FakeLLM::Response.parse({ "text" => "x", "stream" => { "chunk_chars" => 2 } }, 0)
      expect(response.stream.chunk_chars).to eq(2)
      expect(response.resolve(nil).stream.chunk_chars).to eq(2)
      expect(Fleet::Testing::FakeLLM::Response.parse({}, 0).stream.chunk_chars).to eq(16)
    end

    it "rejects malformed stream settings" do
      {
        "x" => "stream must be a mapping",
        { "bogus" => 1 } => "stream: unknown keys bogus",
        { "chunk_chars" => 0 } => "stream.chunk_chars must be a positive integer",
        { "chunk_chars" => "4" } => "stream.chunk_chars must be a positive integer",
        { "delay_ms" => -1 } => "stream.delay_ms must be a non-negative integer",
        { "pause_after_chars" => 3 } => "stream.pause_after_chars and stream.pause_gate go together",
        { "pause_gate" => "g" } => "stream.pause_after_chars and stream.pause_gate go together",
        { "pause_after_chars" => 1.5, "pause_gate" => "g" } =>
          "stream.pause_after_chars must be a non-negative integer",
        { "pause_after_chars" => 1, "pause_gate" => 2 } => "stream.pause_gate must be a string"
      }.each do |raw, message|
        expect { described_class.parse(raw) }.to raise_error(script_error, message)
      end
    end
  end
end

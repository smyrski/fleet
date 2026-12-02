# typed: false
# frozen_string_literal: true

require "ruby_llm"
require_relative "support/live_server"

# RubyLLM's own providers streaming from the fake over a real WEBrick server: what the
# brain accumulates must match the script.
RSpec.describe "FakeLLM streaming through RubyLLM providers" do # rubocop:disable RSpec/DescribeClass
  include FakeLLMLiveServer

  let(:config) do
    RubyLLM::Configuration.new.tap do |c|
      c.anthropic_api_key = "sk-ant"
      c.anthropic_api_base = base_url
      c.openai_api_key = "sk-oai"
      c.openai_api_base = "#{base_url}/v1"
      c.bedrock_api_key = "AKID"
      c.bedrock_secret_key = "secret"
      c.bedrock_region = "us-east-1"
      c.bedrock_api_base = base_url
      c.max_retries = 0
    end
  end
  let(:tool_turn) do
    { "text" => "Checking the alert before acting on it.",
      "tool_calls" => [{ "name" => "scripts__echo", "arguments" => { "text" => "e2e alert", "n" => 3 } },
                       { "name" => "finish", "id" => "fixed_id" }],
      "usage" => { "input_tokens" => 1_200, "output_tokens" => 40, "cache_read_tokens" => 300,
                   "cache_creation_tokens" => 50 },
      "stream" => { "chunk_chars" => 5 } }
  end
  let(:messages) { [RubyLLM::Message.new(role: :user, content: "alert!")] }

  define_method(:stream) do |provider, model|
    chunks = []
    message = provider.complete(messages, tools: {}, temperature: nil, model: model) { |chunk| chunks << chunk }
    [message, chunks]
  end

  define_method(:expect_tool_turn) do |message, chunks, first_id|
    expect(message.content).to eq("Checking the alert before acting on it.")
    expect(chunks.filter_map(&:content).reject(&:empty?)).to start_with("Check", "ing t")
    expect(message.tool_calls.values.map { |c| [c.id, c.name, c.arguments] }).to eq(
      [[first_id, "scripts__echo", { "text" => "e2e alert", "n" => 3 }], ["fixed_id", "finish", {}]]
    )
    expect(message).to have_attributes(output_tokens: 40, cached_tokens: 300, cache_creation_tokens: 50)
  end

  it "streams Anthropic text, tool calls, and usage" do
    load_script("responses" => [tool_turn])
    provider = RubyLLM::Providers::Anthropic.new(config)
    message, chunks = stream(provider, RubyLLM.models.find("claude-sonnet-4-5", "anthropic"))
    expect_tool_turn(message, chunks, "toolu_fake_1_0")
    expect(message.input_tokens).to eq(1_200)
    expect(fake_app.requests.first).to include("api" => "anthropic", "path" => "/v1/messages", "status" => 200)
    expect(fake_app.requests.first["body"]).to include("stream" => true)
  end

  it "streams OpenAI chat-completion chunks with the usage chunk" do
    load_script("responses" => [tool_turn])
    provider = RubyLLM::Providers::OpenAI.new(config)
    message, chunks = stream(provider, RubyLLM.models.find("gpt-4.1-mini", "openai"))
    expect_tool_turn(message, chunks, "call_fake_1_0")
    expect(message.input_tokens).to eq(1_200)
    expect(fake_app.requests.first["body"]).to include("stream" => true,
                                                       "stream_options" => { "include_usage" => true })
  end

  it "streams Bedrock ConverseStream event-stream messages" do
    load_script("responses" => [tool_turn.merge("usage" => tool_turn["usage"].merge("input_tokens" => 2_000))])
    provider = RubyLLM::Providers::Bedrock.new(config)
    message, chunks = stream(provider, RubyLLM.models.find("anthropic.claude-haiku-4-5-20251001-v1:0", "bedrock"))
    expect_tool_turn(message, chunks, "tooluse_fake_1_0")
    # RubyLLM 1.16 subtracts the cache from ConverseStream's inputTokens, which already excludes it.
    expect(message.input_tokens).to eq(2_000 - 300 - 50)
    entry = fake_app.requests.first
    expect(entry).to include("api" => "bedrock", "status" => 200)
    expect(entry["path"]).to end_with("/converse-stream")
  end

  it "streams a plain Anthropic answer and still raises scripted errors" do
    load_script("responses" => [{ "text" => "All clear." },
                                { "error" => { "status" => 529, "type" => "overloaded_error" } }])
    provider = RubyLLM::Providers::Anthropic.new(config)
    model = RubyLLM.models.find("claude-sonnet-4-5", "anthropic")
    message, = stream(provider, model)
    expect(message).to have_attributes(content: "All clear.", input_tokens: 10, output_tokens: 5)
    expect(message.tool_calls).to be_empty
    expect { stream(provider, model) }.to raise_error(RubyLLM::OverloadedError)
  end

  # RubyLLM 1.16's Anthropic stream error parser maps every type but overloaded_error to 500,
  # so the fake's 400 for an unmatched request surfaces as a ServerError when streaming.
  it "answers an unmatched streamed request with a JSON 400 that RubyLLM reads per provider" do
    load_script("responses" => [])
    expect { stream(RubyLLM::Providers::Anthropic.new(config), RubyLLM.models.find("claude-sonnet-4-5", "anthropic")) }
      .to raise_error(RubyLLM::ServerError, /no scripted response matches/)
    expect { stream(RubyLLM::Providers::OpenAI.new(config), RubyLLM.models.find("gpt-4.1-mini", "openai")) }
      .to raise_error(RubyLLM::BadRequestError, /no scripted response matches/)
    bedrock = RubyLLM.models.find("anthropic.claude-haiku-4-5-20251001-v1:0", "bedrock")
    expect { stream(RubyLLM::Providers::Bedrock.new(config), bedrock) }
      .to raise_error(RubyLLM::BadRequestError, /no scripted response matches/)
    expect(fake_app.requests.map { |r| r["status"] }).to eq([400, 400, 400])
  end

  it "raises scripted OpenAI and Bedrock errors from a streamed request" do
    load_script("responses" => [{ "error" => { "status" => 429, "type" => "rate_limit_exceeded" }, "repeat" => true }])
    expect { stream(RubyLLM::Providers::OpenAI.new(config), RubyLLM.models.find("gpt-4.1-mini", "openai")) }
      .to raise_error(RubyLLM::RateLimitError)
    bedrock = RubyLLM.models.find("anthropic.claude-haiku-4-5-20251001-v1:0", "bedrock")
    expect { stream(RubyLLM::Providers::Bedrock.new(config), bedrock) }.to raise_error(RubyLLM::RateLimitError)
  end
end

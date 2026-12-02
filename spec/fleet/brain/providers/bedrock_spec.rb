# typed: false
# frozen_string_literal: true

require "fleet/brain"
require_relative "../../../support/factories"

RSpec.describe Fleet::Brain::Providers::Bedrock do
  let(:config) do
    RubyLLM::Configuration.new.tap do |c|
      c.bedrock_api_key = "AKID"
      c.bedrock_secret_key = "secret"
      c.bedrock_region = "us-east-1"
    end
  end
  let(:provider) { described_class.new(config) }
  let(:model) { RubyLLM.models.find("anthropic.claude-haiku-4-5-20251001-v1:0", "bedrock") }
  let(:point) { { cachePoint: { type: "default" } } }

  define_method(:render) do |messages, tools: {}|
    provider.send(:render_payload, messages, tools: tools, temperature: nil, model: model, tool_prefs: {})
  end

  define_method(:declaration) do |name, cache_point: false|
    Fleet::Brain::ToolDeclaration.new(Factories.tool_schema(name: name), cache_point: cache_point)
  end

  it "keeps RubyLLM's bedrock slug and configuration" do
    expect(described_class.slug).to eq("bedrock")
    expect(provider.api_base).to eq("https://bedrock-runtime.us-east-1.amazonaws.com")
  end

  it "appends a cachePoint entry after the tools when the last declaration asks for one" do
    tools = { a: declaration("a"), b: declaration("b", cache_point: true) }
    specs = render([RubyLLM::Message.new(role: :user, content: "hi")], tools: tools)[:toolConfig][:tools]
    expect(specs.map { |t| t.dig(:toolSpec, :name) || t.keys.first }).to eq(["a", "b", :cachePoint])
    expect(specs.last).to eq(point)
  end

  it "leaves the tools alone without a request for a checkpoint, or without tools" do
    tools = { a: declaration("a"), b: declaration("b") }
    expect(render([RubyLLM::Message.new(role: :user, content: "hi")], tools: tools)[:toolConfig][:tools].size).to eq(2)
    expect(render([RubyLLM::Message.new(role: :user, content: "hi")])).not_to have_key(:toolConfig)
  end

  it "folds consecutive messages of one role into a single turn, blocks in order" do
    call = RubyLLM::ToolCall.new(id: "t1", name: "a", arguments: {})
    messages = [RubyLLM::Message.new(role: :user, content: "go"),
                RubyLLM::Message.new(role: :user, content: RubyLLM::Content::Raw.new([point])),
                RubyLLM::Message.new(role: :assistant, content: "", tool_calls: { "t1" => call }),
                RubyLLM::Message.new(role: :tool, content: "out", tool_call_id: "t1"),
                RubyLLM::Message.new(role: :user, content: RubyLLM::Content::Raw.new([point])),
                RubyLLM::Message.new(role: :user, content: "ctx")]
    rendered = render(messages)[:messages]
    expect(rendered.map { |m| m[:role] }).to eq(%w[user assistant user])
    expect(rendered[0][:content]).to eq([{ text: "go" }, point])
    expect(rendered[2][:content]).to eq([{ toolResult: { toolUseId: "t1", content: [{ text: "out" }] } }, point,
                                         { text: "ctx" }])
  end

  it "reports uncached input from totalTokens, and inputTokens when the total is missing" do
    response = Struct.new(:body).new(
      { "output" => { "message" => { "role" => "assistant", "content" => [{ "text" => "ok" }] } },
        "usage" => { "inputTokens" => 12, "outputTokens" => 5, "totalTokens" => 1_317,
                     "cacheReadInputTokens" => 1_100, "cacheWriteInputTokens" => 200 } }
    )
    message = provider.send(:parse_completion_response, response)
    expect(message).to have_attributes(input_tokens: 12, cached_tokens: 1_100, cache_creation_tokens: 200,
                                       output_tokens: 5)
    response.body["usage"] = { "inputTokens" => 30, "outputTokens" => 5 }
    expect(provider.send(:parse_completion_response, response).input_tokens).to eq(30)
    response.body["usage"] = {}
    expect(provider.send(:parse_completion_response, response).input_tokens).to be_nil
  end

  it "reports uncached input the same way from a ConverseStream metadata event" do
    provider.instance_variable_set(:@model, RubyLLM::Model::Info.default("anthropic.claude-x", "bedrock"))
    usage = { "inputTokens" => 12, "outputTokens" => 5, "totalTokens" => 1_317, "cacheReadInputTokens" => 1_100,
              "cacheWriteInputTokens" => 200 }
    chunk = provider.send(:build_chunk, { "metadata" => { "usage" => usage } })
    expect(chunk).to have_attributes(input_tokens: 12, cached_tokens: 1_100, cache_creation_tokens: 200,
                                     output_tokens: 5)
    expect(provider.send(:build_chunk, { "usage" => { "inputTokens" => 30 } }).input_tokens).to eq(30)
    expect(provider.send(:build_chunk, { "message" => { "usage" => { "input_tokens" => 9 } } }).input_tokens).to eq(9)
    expect(provider.send(:build_chunk, { "contentBlockDelta" => { "delta" => { "text" => "hi" } } }))
      .to have_attributes(content: "hi", input_tokens: nil)
  end

  describe "signing" do
    let(:path) { "/model/us.anthropic.claude-haiku-4-5-20251001-v1:0/converse" }
    let(:body) { '{"messages":[]}' }
    let(:now) { Time.utc(2026, 11, 2, 10, 0, 0) }

    after { described_class.credential_source = nil }

    define_method(:source) do |key, token: nil|
      snapshot = Fleet::AwsCredentials::Snapshot.new(access_key_id: key, secret_access_key: "secret",
                                                     session_token: token)
      Fleet::AwsCredentials::Source.new(fetcher: Fleet::AwsCredentials::Static.new(snapshot))
    end

    it "signs exactly as RubyLLM does for the same static keys" do
      allow(Time).to receive(:now).and_return(now)
      config.bedrock_session_token = "tok"
      ruby_llm = provider.send(:sign_headers, "POST", path, body)
      described_class.credential_source = source("AKID", token: "tok")
      expect(provider.send(:sign_headers, "POST", path, body)).to eq(ruby_llm)
      expect(ruby_llm["Authorization"]).to start_with("AWS4-HMAC-SHA256 Credential=AKID/20261102/us-east-1/bedrock/")
    end

    it "signs every request with the credential source's current credentials" do
      credentials = Fleet::AwsCredentials::Source.new(fetcher: Fleet::AwsCredentials::Static.new(
        Fleet::AwsCredentials::Snapshot.new(access_key_id: "ASIAONE", secret_access_key: "s")
      ))
      described_class.credential_source = credentials
      allow(credentials).to receive(:credentials).and_return(
        Aws::Sigv4::Credentials.new(access_key_id: "ASIAONE", secret_access_key: "s", session_token: "t1"),
        Aws::Sigv4::Credentials.new(access_key_id: "ASIATWO", secret_access_key: "s", session_token: "t2")
      )
      first = provider.send(:sign_headers, "POST", path, body)
      second = provider.send(:sign_headers, "GET", "/foundation-models", "", base_url: "http://fake:9/x")
      expect(first).to include("X-Amz-Security-Token" => "t1", "Content-Type" => "application/json")
      expect(first["Authorization"]).to include("Credential=ASIAONE/")
      expect(second["Authorization"]).to include("Credential=ASIATWO/")
      expect(second["X-Amz-Security-Token"]).to eq("t2")
    end

    it "needs only a region in config when a credential source is set" do
      expect(described_class.configuration_requirements).to eq(%i[bedrock_api_key bedrock_secret_key bedrock_region])
      described_class.credential_source = source("ASIA")
      expect(described_class.configuration_requirements).to eq(%i[bedrock_region])
      keyless = RubyLLM::Configuration.new.tap { |c| c.bedrock_region = "us-east-1" }
      expect { described_class.new(keyless) }.not_to raise_error
      expect(RubyLLM::Providers::Bedrock.configuration_requirements).to include(:bedrock_api_key)
    end
  end
end

# typed: false
# frozen_string_literal: true

# Router scenarios assert on the full wire request.
require "json"
require "fleet/brain"
require_relative "../../support/factories"

RSpec.describe Fleet::Brain::ModelRouter do
  let(:config) do
    RubyLLM::Configuration.new.tap do |c|
      c.anthropic_api_key = "test-key"
      c.openai_api_key = "test-key"
      c.bedrock_api_key = "AKIDEXAMPLE"
      c.bedrock_secret_key = "secret"
      c.bedrock_region = "us-east-1"
      c.max_retries = 0
    end
  end
  let(:markers) { Fleet::Brain::PromptLayout::Markers }
  let(:models) do
    Fleet::ModelConfig.from_hash(
      { "aliases" => { "default-smart" => ["anthropic/claude-sonnet-4-6", "default-fast"],
                       "default-fast" => ["anthropic/claude-haiku-4-5"],
                       "cross" => %w[anthropic/claude-sonnet-4-6 openai/gpt-5 triton/llama-3-3-70b-instruct] },
        "providers" => {
          "anthropic" => { "kind" => "native", "prompt_cache" => "breakpoints" },
          "bedrock" => { "kind" => "native", "prompt_cache" => "cache_points" },
          "openai" => { "kind" => "native", "prompt_cache" => "automatic" },
          "ollama" => { "kind" => "native" },
          "acme" => { "kind" => "native" },
          "triton" => {
            "kind" => "openai_compatible", "base_url" => "http://triton:9000/v1", "prompt_cache" => "automatic",
            "api_key_env" => "TRITON_API_KEY", "base_url_env" => "TRITON_BASE_URL",
            "models" => {
              "llama-3-3-70b-instruct" => { "context_window" => 131_072, "max_output_tokens" => 8_192,
                                            "tools" => true },
              "llama-base" => { "context_window" => 8_192, "max_output_tokens" => 1_024, "tools" => false }
            }
          }
        } }
    )
  end
  let(:env) { {} }
  let(:router) { described_class.new(models: models, config: config, env: env) }
  let(:endpoint) { "https://api.anthropic.com/v1/messages" }
  let(:openai_endpoint) { "https://api.openai.com/v1/chat/completions" }
  let(:triton_endpoint) { "http://triton:9000/v1/chat/completions" }
  let(:rows) do
    [Fleet::Registry::MessageRecord.new(id: "s", run_id: "r", epoch: 0, seq: 0, role: "system", content: "sys",
                                        created_at: "t"),
     Fleet::Registry::MessageRecord.new(id: "u", run_id: "r", epoch: 0, seq: 1, role: "user", content: "hi",
                                        created_at: "t")]
  end

  # Completes through the router with the real prompt layout, recording the cache markers
  # the router asked each candidate's request to be laid out with.
  define_method(:complete) do |spec, tools: true, caches: [], tool_choice: nil, cache_key: nil|
    router.complete(spec: spec) do |markers|
      caches << markers
      layout = Fleet::Brain::PromptLayout.new(markers: markers)
      Fleet::Brain::ModelRouter::Request.new(messages: layout.messages(rows, trailer: "ctx"),
                                             tools: tools ? layout.tools([Factories.tool_schema]) : {},
                                             tool_choice: tool_choice, cache_key: cache_key)
    end
  end

  define_method(:converse_response) do
    { status: 200, headers: { "Content-Type" => "application/json" },
      body: { output: { message: { role: "assistant", content: [
        { text: "Checking." }, { toolUse: { toolUseId: "tu_1", name: "loki__query", input: { q: "x" } } }
      ] } },
              stopReason: "tool_use",
              usage: { inputTokens: 12, outputTokens: 5, totalTokens: 1_317, cacheReadInputTokens: 1_100,
                       cacheWriteInputTokens: 200 } }.to_json }
  end

  define_method(:converse_endpoint) do |model|
    "https://bedrock-runtime.us-east-1.amazonaws.com/model/#{model}/converse"
  end

  define_method(:anthropic_response) do |model:, tool_use: true|
    content = [{ type: "text", text: "Checking." }]
    content << { type: "tool_use", id: "toolu_1", name: "loki__query", input: { "q" => "x" } } if tool_use
    { status: 200, headers: { "Content-Type" => "application/json" },
      body: { id: "msg_1", model: model, content: content, stop_reason: tool_use ? "tool_use" : "end_turn",
              usage: { input_tokens: 10, output_tokens: 5, cache_read_input_tokens: 7,
                       cache_creation_input_tokens: 3 } }.to_json }
  end

  define_method(:openai_response) do |model:|
    call = { id: "call_1", type: "function", function: { name: "loki__query", arguments: { q: "x" }.to_json } }
    { status: 200, headers: { "Content-Type" => "application/json" },
      body: { id: "chatcmpl_1", object: "chat.completion", model: model,
              choices: [{ index: 0, finish_reason: "tool_calls",
                          message: { role: "assistant", content: "Checking.", tool_calls: [call] } }],
              usage: { prompt_tokens: 1_200, completion_tokens: 5, total_tokens: 1_205,
                       prompt_tokens_details: { cached_tokens: 1_024 } } }.to_json }
  end

  define_method(:overloaded) do
    { status: 529, body: { error: { message: "overloaded" } }.to_json,
      headers: { "Content-Type" => "application/json" } }
  end

  describe "#candidates" do
    it "expands config aliases recursively, keeps order and drops duplicates" do
      spec = Factories.model_spec(primary: "default-smart", fallbacks: ["anthropic/claude-haiku-4-5", "openai/gpt-5"])
      expect(router.candidates(spec).map(&:to_s))
        .to eq(%w[anthropic/claude-sonnet-4-6 anthropic/claude-haiku-4-5 openai/gpt-5])
    end

    it "uses the platform model config by default" do
      default = described_class.new(config: config)
      expect(default.models.expand("default-smart")).to eq(Fleet::ModelConfig.default.expand("default-smart"))
    end

    it "rejects names that are neither aliases nor provider/model" do
      expect { router.candidates(Factories.model_spec(primary: "sonnet")) }
        .to raise_error(described_class::RoutingError) { |e| expect(e.retryable).to be(false) }
      expect { router.candidates(Factories.model_spec(primary: "anthropic/")) }
        .to raise_error(described_class::RoutingError)
    end
  end

  describe "#resolve" do
    define_method(:resolve) do |name|
      router.resolve(described_class::Candidate.new(provider: name.split("/")[0], model: name.split("/")[1]))
    end

    it "refuses providers outside the model config, unknown to RubyLLM, and hosted models missing from the registry" do
      expect { resolve("nope/x") }.to raise_error(described_class::RoutingError, /not in the platform model config/)
      expect { resolve("acme/x") }.to raise_error(described_class::RoutingError, /unknown provider "acme"/)
      expect { resolve("anthropic/claude-99") }
        .to raise_error(described_class::RoutingError, /not in the refreshed model registry/)
    end

    it "lets local providers declare models the registry has never seen" do
      config.ollama_api_base = "http://localhost:11434"
      resolved = resolve("ollama/llama-local")
      expect(resolved.info.id).to eq("llama-local")
      expect(resolved.provider).to be_a(RubyLLM::Providers::Ollama)
    end

    it "serves self-hosted models through the OpenAI provider at the endpoint's base URL" do
      resolved = resolve("triton/llama-3-3-70b-instruct")
      expect(resolved.provider).to be_a(RubyLLM::Providers::OpenAI)
      expect(resolved.provider.api_base).to eq("http://triton:9000/v1")
      expect(resolved.provider.headers["Authorization"]).to eq("Bearer unused")
      expect(resolved.info).to have_attributes(context_window: 131_072, max_output_tokens: 8_192)
      expect(resolved.info.supports_functions?).to be(true)
      expect(resolve("triton/llama-base").info.supports_functions?).to be(false)
      expect(config.openai_api_base).to be_nil
    end

    it "takes the endpoint key and base URL from the configured environment variables when set" do
      env.merge!("TRITON_API_KEY" => "tk", "TRITON_BASE_URL" => "http://fake-llm:8080/v1")
      expect(resolve("triton/llama-3-3-70b-instruct").provider.api_base).to eq("http://fake-llm:8080/v1")
      expect(resolve("triton/llama-3-3-70b-instruct").provider.headers["Authorization"]).to eq("Bearer tk")
    end

    it "refuses self-hosted models the config does not declare" do
      expect { resolve("triton/mystery") }
        .to raise_error(described_class::RoutingError, /not declared under providers.triton.models/)
    end
  end

  describe "#complete" do
    it "returns the raw message with unexecuted tool calls and records latency" do
      stub_request(:post, endpoint).to_return(anthropic_response(model: "claude-sonnet-4-6"))
      result = complete(Factories.model_spec(primary: "default-smart"))
      expect(result.provider).to eq("anthropic")
      expect(result.model).to start_with("claude-sonnet-4-6")
      expect(result.message.tool_calls.keys).to eq(["toolu_1"])
      expect(result.message.cached_tokens).to eq(7)
      expect(result.latency_ms).to be >= 0
    end

    it "lays Anthropic requests out with cache breakpoints, max_tokens and temperature" do
      stub_request(:post, endpoint).to_return(anthropic_response(model: "claude-haiku-4-5"))
      spec = Factories.model_spec(primary: "default-fast",
                                  params: Fleet::Contracts::ModelParams.new(temperature: 0.2, max_output_tokens: 512))
      caches = []
      complete(spec, caches: caches)
      expect(caches).to eq([markers::CacheControl])
      expect(WebMock).to(have_requested(:post, endpoint).with do |req|
        body = JSON.parse(req.body)
        body["system"] == [{ "type" => "text", "text" => "sys", "cache_control" => { "type" => "ephemeral" } }] &&
          body["tools"].last["cache_control"] == { "type" => "ephemeral" } &&
          body["tools"].last["input_schema"] == { "type" => "object", "properties" => {} } &&
          body["max_tokens"] == 512 && body["temperature"].to_s == "0.2" &&
          body["messages"].first["content"].first["cache_control"] == { "type" => "ephemeral" }
      end)
    end

    it "falls back across providers: Anthropic overloaded, then OpenAI with a plain layout" do
      stub_request(:post, endpoint).to_return(overloaded)
      stub_request(:post, openai_endpoint).to_return(openai_response(model: "gpt-5"))
      caches = []
      result = complete(Factories.model_spec(primary: "cross"), caches: caches)
      expect(caches).to eq([markers::CacheControl, markers::None])
      expect(result).to have_attributes(provider: "openai", model: "gpt-5")
      expect(result.message.tool_calls.values.first.arguments).to eq({ "q" => "x" })
      # OpenAI caches the stable prefix by itself; RubyLLM reports reads apart from fresh input.
      expect(result.message).to have_attributes(input_tokens: 176, cached_tokens: 1_024, output_tokens: 5)
      expect(WebMock).to(have_requested(:post, openai_endpoint).with do |req|
        body = JSON.parse(req.body)
        body["model"] == "gpt-5" && body["max_completion_tokens"] == 4096 && !body.key?("max_tokens") &&
          body["messages"].first == { "role" => "developer", "content" => "sys" } &&
          !req.body.include?("cache_control") && body["tools"].first["function"]["name"] == "loki__query"
      end)
    end

    it "falls back to the self-hosted Triton endpoint when hosted providers are down" do
      stub_request(:post, endpoint).to_return(overloaded)
      stub_request(:post, openai_endpoint).to_return(status: 503, body: "down")
      stub_request(:post, triton_endpoint).to_return(openai_response(model: "llama-3-3-70b-instruct"))
      caches = []
      result = complete(Factories.model_spec(primary: "cross"), caches: caches)
      expect(caches).to eq([markers::CacheControl, markers::None, markers::None])
      expect(result).to have_attributes(provider: "triton", model: "llama-3-3-70b-instruct")
      expect(result.message.tool_calls.keys).to eq(["call_1"])
      expect(WebMock).to(have_requested(:post, triton_endpoint).with do |req|
        body = JSON.parse(req.body)
        body["model"] == "llama-3-3-70b-instruct" && body["max_tokens"] == 4096 &&
          body["messages"].first == { "role" => "system", "content" => "sys" } &&
          !req.body.include?("cache_control") && req.headers["Authorization"] == "Bearer unused"
      end)
    end

    it "falls through to the next candidate on provider errors" do
      stub_request(:post, endpoint).to_return(overloaded, anthropic_response(model: "claude-haiku-4-5"))
      expect(complete(Factories.model_spec(primary: "default-smart")).model).to start_with("claude-haiku-4-5")
    end

    it "raises a retryable error when every candidate fails" do
      stub_request(:post, endpoint).to_return(status: 503, body: "down")
      expect { complete(Factories.model_spec(primary: "default-smart")) }
        .to raise_error(described_class::RoutingError, /all model candidates failed/) { |e|
              expect(e.retryable).to be(true)
            }
    end

    it "retries once without temperature when the model rejects it" do
      bodies = []
      rejection = { status: 400, headers: { "Content-Type" => "application/json" },
                    body: { error: { message: "`temperature` is deprecated for this model." } }.to_json }
      stub_request(:post, endpoint).with { |req| bodies << JSON.parse(req.body) }
                                   .to_return(rejection, anthropic_response(model: "claude-sonnet-4-6"))
      spec = Factories.model_spec(primary: "default-fast", params: Fleet::Contracts::ModelParams.new(temperature: 0.2))
      expect(complete(spec).provider).to eq("anthropic")
      expect(bodies.first).to include("temperature" => 0.2)
      expect(bodies.last).not_to have_key("temperature")
    end

    it "fails fast on other non-transient provider errors" do
      stub_request(:post, endpoint).to_return(status: 401, body: { error: { message: "invalid x-api-key" } }.to_json,
                                              headers: { "Content-Type" => "application/json" })
      expect { complete(Factories.model_spec(primary: "default-fast")) }
        .to raise_error(described_class::RoutingError, /Unauthorized/) { |e| expect(e.retryable).to be(false) }
    end

    it "reports a context-length rejection without trying the fallbacks" do
      too_long = { status: 400, headers: { "Content-Type" => "application/json" },
                   body: { error: { message: "prompt is too long: 210000 tokens > 200000 maximum" } }.to_json }
      stub_request(:post, endpoint).to_return(too_long)
      expect { complete(Factories.model_spec(primary: "default-smart")) }
        .to raise_error(described_class::ContextLengthError, /prompt is too long/) { |e|
              expect(e.retryable).to be(false)
            }
      expect(WebMock).to have_requested(:post, endpoint).once
    end

    it "fails fast on request errors" do
      stub_request(:post, endpoint).to_return(status: 400, body: { error: { message: "bad request" } }.to_json,
                                              headers: { "Content-Type" => "application/json" })
      expect { complete(Factories.model_spec(primary: "default-fast")) }
        .to raise_error(described_class::RoutingError, /BadRequestError/) { |e| expect(e.retryable).to be(false) }
    end

    it "lays Bedrock Claude requests out with Converse cachePoints and records the cache tokens" do
      model = "anthropic.claude-haiku-4-5-20251001-v1:0"
      stub_request(:post, converse_endpoint(model)).to_return(converse_response)
      caches = []
      result = complete(Factories.model_spec(primary: "bedrock/#{model}"), caches: caches)
      expect(caches).to eq([markers::CachePoint])
      expect(result.message.tool_calls.keys).to eq(["tu_1"])
      # Converse inputTokens excludes cache reads and writes; the uncached input comes from totalTokens.
      expect(result.message).to have_attributes(input_tokens: 12, cached_tokens: 1_100, cache_creation_tokens: 200)
      point = { "cachePoint" => { "type" => "default" } }
      expect(WebMock).to(have_requested(:post, converse_endpoint(model)).with do |req|
        body = JSON.parse(req.body)
        body["system"] == [{ "text" => "sys" }, point] && body["toolConfig"]["tools"].last == point &&
          body["toolConfig"]["tools"].size == 2 && !body.key?("tools") && !req.body.include?("cache_control") &&
          body["messages"] == [{ "role" => "user", "content" => [{ "text" => "hi" }, point, { "text" => "ctx" }] }] &&
          body["inferenceConfig"]["maxTokens"] == 4096 && req.headers["Authorization"].start_with?("AWS4-HMAC-SHA256")
      end)
    end

    it "treats unobtainable AWS credentials as a provider failure: next candidate, then a retryable error" do
      failing = Class.new do
        include Fleet::AwsCredentials::Fetcher

        define_method(:fetch) do
          raise Fleet::AwsCredentials::Error, "web identity (role r): STS AssumeRoleWithWebIdentity failed"
        end
        define_method(:description) { "failing" }
      end
      Fleet::Brain::Providers::Bedrock.credential_source = Fleet::AwsCredentials::Source.new(fetcher: failing.new)
      stub_request(:post, endpoint).to_return(anthropic_response(model: "claude-haiku-4-5"))
      bedrock = "bedrock/anthropic.claude-haiku-4-5-20251001-v1:0"
      spec = Factories.model_spec(primary: bedrock, fallbacks: ["anthropic/claude-haiku-4-5"])
      expect(complete(spec).provider).to eq("anthropic")
      expect { complete(Factories.model_spec(primary: bedrock)) }
        .to raise_error(described_class::RoutingError, /Fleet::AwsCredentials::Error: web identity \(role r\)/) { |e|
              expect(e.retryable).to be(true)
            }
    ensure
      Fleet::Brain::Providers::Bedrock.credential_source = nil
    end

    it "gives Bedrock models without a tools checkpoint or without caching the matching layout" do
      nova = "amazon.nova-pro-v1:0"
      stub_request(:post, converse_endpoint(nova)).to_return(converse_response)
      old = "anthropic.claude-3-haiku-20240307-v1:0"
      stub_request(:post, converse_endpoint(old)).to_return(converse_response)
      caches = []
      complete(Factories.model_spec(primary: "bedrock/#{nova}"), caches: caches)
      complete(Factories.model_spec(primary: "bedrock/#{old}"), caches: caches)
      expect(caches).to eq([markers::CachePointNoTools, markers::None])
      expect(WebMock).to(have_requested(:post, converse_endpoint(nova)).with do |req|
        body = JSON.parse(req.body)
        body["toolConfig"]["tools"].size == 1 && body["system"].size == 2 && req.body.include?("cachePoint")
      end)
      expect(WebMock).to(have_requested(:post, converse_endpoint(old)).with { |req| !req.body.include?("cachePoint") })
    end

    it "keeps the tools on a final turn with tool_choice none, and keys OpenAI's prompt cache" do
      stub_request(:post, endpoint).to_return(anthropic_response(model: "claude-haiku-4-5", tool_use: false))
      stub_request(:post, openai_endpoint).to_return(openai_response(model: "gpt-5"))
      complete(Factories.model_spec(primary: "default-fast"), tool_choice: :none, cache_key: "fleet-k")
      complete(Factories.model_spec(primary: "openai/gpt-5"), tool_choice: :none, cache_key: "fleet-k")
      expect(WebMock).to(have_requested(:post, endpoint).with do |req|
        body = JSON.parse(req.body)
        body["tool_choice"] == { "type" => "none" } && body["tools"].size == 1 && !body.key?("prompt_cache_key")
      end)
      expect(WebMock).to(have_requested(:post, openai_endpoint).with do |req|
        body = JSON.parse(req.body)
        body["tool_choice"] == "none" && body["prompt_cache_key"] == "fleet-k" && body["tools"].size == 1
      end)
    end

    it "sends no prompt cache key to self-hosted OpenAI-compatible endpoints" do
      stub_request(:post, triton_endpoint).to_return(openai_response(model: "llama-3-3-70b-instruct"))
      complete(Factories.model_spec(primary: "triton/llama-3-3-70b-instruct"), cache_key: "fleet-k")
      expect(WebMock).to(have_requested(:post, triton_endpoint).with { |req| !req.body.include?("prompt_cache_key") })
    end

    it "skips models that cannot call tools, but uses them for tool-free turns" do
      spec = Factories.model_spec(primary: "triton/llama-base")
      expect { complete(spec) }.to raise_error(described_class::RoutingError, /does not support tool calling/)
      stub_request(:post, triton_endpoint).to_return(openai_response(model: "llama-base"))
      expect(complete(spec, tools: false).provider).to eq("triton")
    end
  end

  describe "#complete with a listener (streaming)" do
    let(:listener) do
      Class.new do
        include Fleet::Brain::StreamListener

        attr_reader :events

        define_method(:initialize) { @events = [] }
        define_method(:start) { |provider:, model:| @events << [:start, provider, model] }
        define_method(:delta) { |text| @events << [:delta, text] }
      end.new
    end

    define_method(:streamed) do |spec|
      router.complete(spec: spec, listener: listener) do |markers|
        layout = Fleet::Brain::PromptLayout.new(markers: markers)
        Fleet::Brain::ModelRouter::Request.new(messages: layout.messages(rows, trailer: "ctx"),
                                               tools: layout.tools([Factories.tool_schema]))
      end
    end

    define_method(:sse) do |events|
      { status: 200, headers: { "Content-Type" => "text/event-stream" },
        body: events.map { |type, data| "event: #{type}\ndata: #{JSON.generate(data.merge(type: type))}\n\n" }.join }
    end

    define_method(:anthropic_stream) do |model|
      sse([["message_start", { message: { id: "msg_1", model: model, role: "assistant", content: [],
                                          usage: { input_tokens: 10, output_tokens: 1, cache_read_input_tokens: 7,
                                                   cache_creation_input_tokens: 3 } } }],
           ["content_block_start", { index: 0, content_block: { type: "text", text: "" } }],
           ["content_block_delta", { index: 0, delta: { type: "text_delta", text: "Check" } }],
           ["content_block_delta", { index: 0, delta: { type: "text_delta", text: "ing." } }],
           ["content_block_stop", { index: 0 }],
           ["content_block_start", { index: 1, content_block: { type: "tool_use", id: "toolu_1",
                                                                name: "loki__query", input: {} } }],
           ["content_block_delta", { index: 1, delta: { type: "input_json_delta", partial_json: "{\"q\":" } }],
           ["content_block_delta", { index: 1, delta: { type: "input_json_delta", partial_json: "\"x\"}" } }],
           ["content_block_stop", { index: 1 }],
           ["message_delta", { delta: { stop_reason: "tool_use" }, usage: { output_tokens: 5 } }],
           ["message_stop", {}]])
    end

    it "streams text to the listener with the cached layout unchanged, and assembles the message and usage" do
      stub_request(:post, endpoint).to_return(anthropic_stream("claude-haiku-4-5"))
      result = streamed(Factories.model_spec(primary: "default-fast"))
      expect(listener.events).to eq([[:start, "anthropic", "claude-haiku-4-5-20251001"], [:delta, "Check"],
                                     [:delta, "ing."]])
      message = result.message
      expect(message.content).to eq("Checking.")
      expect(message.tool_calls.values.map { |c| [c.id, c.name, c.arguments] })
        .to eq([["toolu_1", "loki__query", { "q" => "x" }]])
      expect(message).to have_attributes(input_tokens: 10, output_tokens: 5, cached_tokens: 7,
                                         cache_creation_tokens: 3)
      expect(WebMock).to(have_requested(:post, endpoint).with do |req|
        body = JSON.parse(req.body)
        body["stream"] == true && body.dig("system", 0, "cache_control") == { "type" => "ephemeral" } &&
          body["tools"].last["cache_control"] == { "type" => "ephemeral" }
      end)
    end

    it "starts again for a fallback candidate after a provider error" do
      stub_request(:post, endpoint).to_return(overloaded, anthropic_stream("claude-haiku-4-5"))
      streamed(Factories.model_spec(primary: "default-smart"))
      expect(listener.events.select { |e| e.first == :start }.map { |e| e[2] })
        .to eq(%w[claude-sonnet-4-6 claude-haiku-4-5-20251001])
    end

    it "classifies a rejected streamed request by its status and asks again unstreamed for the exact error" do
      bad = { status: 400, headers: { "Content-Type" => "application/json" },
              body: { type: "error", error: { type: "invalid_request_error", message: "bad tools" } }.to_json }
      stub_request(:post, endpoint).to_return(bad)
      expect { streamed(Factories.model_spec(primary: "anthropic/claude-haiku-4-5")) }
        .to raise_error(described_class::RoutingError, /BadRequestError: bad tools/) { |e|
          expect(e.retryable).to be(false)
        }
      expect(listener.events.count { |e| e.first == :start }).to eq(2)
      expect(WebMock).to have_requested(:post, endpoint).twice
    end

    it "waits for the rest of a failed streamed body before classifying it" do
      provider = Fleet::Brain::Providers::Anthropic.new(config)
      expect(provider.send(:handle_failed_response, '{"type":"err', +"", nil)).to be_nil
    end

    it "does not stream a provider configured with stream: false, but still announces the call" do
      hash = { "providers" => { "anthropic" => { "kind" => "native", "prompt_cache" => "breakpoints",
                                                 "stream" => false } } }
      quiet = described_class.new(models: Fleet::ModelConfig.from_hash(hash), config: config, env: env)
      stub_request(:post, endpoint).to_return(anthropic_response(model: "claude-haiku-4-5"))
      quiet.complete(spec: Factories.model_spec(primary: "anthropic/claude-haiku-4-5"), listener: listener) do |m|
        layout = Fleet::Brain::PromptLayout.new(markers: m)
        Fleet::Brain::ModelRouter::Request.new(messages: layout.messages(rows, trailer: "ctx"), tools: {})
      end
      expect(listener.events).to eq([[:start, "anthropic", "claude-haiku-4-5-20251001"]])
      expect(WebMock).to(have_requested(:post, endpoint).with { |req| !JSON.parse(req.body)["stream"] })
    end
  end
end

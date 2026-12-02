# typed: false
# frozen_string_literal: true

require "json"
require "rack/mock"
require "stringio"
require "fleet/testing/fake_llm"

RSpec.describe Fleet::Testing::FakeLLM::App do
  subject(:app) { described_class.new(models: %w[m1], hold_timeout_ms: 5_000) }

  let(:anthropic_body) do
    { "model" => "claude-sonnet-4-5", "messages" => [{ "role" => "user", "content" => "alert!" }] }
  end

  define_method(:request) do |method, path, body: nil, headers: {}, raw: nil|
    input = raw || (body.nil? ? "" : JSON.generate(body))
    env = Rack::MockRequest.env_for(path, method: method, input: input).merge(headers)
    status, _headers, chunks = app.call(env)
    [status, JSON.parse(chunks.join)]
  end

  define_method(:load_script) do |script|
    request("PUT", "/_fake/script", body: script)
  end

  describe "control endpoints" do
    it "loads a script, reports health, and resets" do
      loaded = load_script("name" => "s", "responses" => [{ "text" => "x" }])
      expect(loaded).to eq([200, { "name" => "s", "responses" => 1 }])
      expect(request("POST", "/_fake/script", body: { "responses" => [] }).first).to eq(200)
      expect(request("GET", "/_fake/health")).to eq([200, { "ok" => true, "script" => "unnamed", "requests" => 0 }])
      expect(request("POST", "/_fake/reset")).to eq([200, { "reset" => true }])
    end

    it "rejects bad scripts with 422" do
      expect(request("PUT", "/_fake/script", raw: "{")).to match([422, { "error" => be_a(String) }])
      expect(load_script("responses" => "x")).to eq([422, { "error" => "responses must be a list" }])
    end

    it "404s unknown control paths and non-POST gate calls" do
      expect(request("GET", "/_fake/nope").first).to eq(404)
      expect(request("GET", "/_fake/gates/g").first).to eq(404)
      expect(request("GET", "/v2/other")).to eq([404, { "error" => "fake-llm: no route for GET /v2/other" }])
    end

    it "lists models" do
      expect(request("GET", "/v1/models").last["data"].map { |m| m["id"] }).to eq(%w[m1])
    end
  end

  describe "provider endpoints" do
    it "answers Anthropic requests in order and logs them with redacted secrets" do
      load_script("responses" => [
                    { "text" => "", "tool_calls" => [{ "name" => "scripts__echo", "arguments" => { "t" => 1 } }] },
                    { "match" => { "tool_result" => "echoed" }, "text" => "done" }
                  ])
      secrets = { "HTTP_X_API_KEY" => "k", "HTTP_ANTHROPIC_VERSION" => "2023-06-01" }
      status, body = request("POST", "/v1/messages", body: anthropic_body, headers: secrets)
      expect(status).to eq(200)
      expect(body["content"].first["name"]).to eq("scripts__echo")

      follow_up = anthropic_body.merge("messages" => [
                                         { "role" => "assistant", "content" => [{ "type" => "tool_use", "id" => "a",
                                                                                  "name" => "scripts__echo" }] },
                                         { "role" => "user",
                                           "content" => [{ "type" => "tool_result", "tool_use_id" => "a",
                                                           "content" => "echoed" }] }
                                       ])
      expect(request("POST", "/v1/messages",
                     body: follow_up).last["content"]).to eq([{ "type" => "text", "text" => "done" }])

      log = app.requests
      expect(log.map { |r| r.slice("seq", "api", "response_index", "status") }).to eq(
        [{ "seq" => 1, "api" => "anthropic", "response_index" => 0, "status" => 200 },
         { "seq" => 2, "api" => "anthropic", "response_index" => 1, "status" => 200 }]
      )
      expect(log.first["headers"]).to eq("anthropic-version" => "2023-06-01", "x-api-key" => "[redacted]")
      expect(request("GET", "/_fake/requests").last["requests"].size).to eq(2)
    end

    it "answers OpenAI requests and keeps repeat responses" do
      load_script("responses" => [{ "text" => "again", "repeat" => true }])
      2.times do
        status, body = request("POST", "/v1/chat/completions", body: { "model" => "triton", "messages" => [] },
                                                               headers: { "HTTP_AUTHORIZATION" => "Bearer x" })
        expect([status, body.dig("choices", 0, "message", "content")]).to eq([200, "again"])
      end
      expect(app.requests.last["headers"]).to eq("authorization" => "[redacted]")
    end

    it "fails unmatched requests with a non-retryable 400 that names the request" do
      status, body = request("POST", "/v1/messages", body: anthropic_body)
      expect(status).to eq(400)
      expect(body.dig("error", "message")).to include("no scripted response matches request #1", "alert!")
      long = anthropic_body.merge("messages" => [{ "role" => "user", "content" => "#{'a' * 10}#{'z' * 300}" }])
      expect(request("POST", "/v1/messages", body: long).last.dig("error", "message")).to end_with(": #{'z' * 300}")
      expect(app.requests.first).to include("response_index" => nil, "status" => 400)
    end

    it "fills captured arguments from the latest tool result, and fails the request when nothing matches" do
      capture = { "from_tool_result" => 'offer_id: "([0-9a-f]+)"', "occurrence" => 2 }
      load_script("responses" => [{ "tool_calls" => [{ "name" => "execute_remedy_plan", "id" => "t1",
                                                       "arguments" => { "offer_id" => capture, "note" => "x" } }],
                                    "repeat" => true }])
      result = "Blocked.\n  execute_remedy_plan(offer_id: \"aa11\")\n  execute_remedy_plan(offer_id: \"bb22\")"
      body = anthropic_body.merge("messages" => [
                                    { "role" => "assistant",
                                      "content" => [{ "type" => "tool_use", "id" => "t0", "name" => "x",
                                                      "input" => {} }] },
                                    { "role" => "user",
                                      "content" => [{ "type" => "tool_result", "tool_use_id" => "t0",
                                                      "content" => result }] }
                                  ])
      status, reply = request("POST", "/v1/messages", body: body)
      expect([status, reply.dig("content", 0, "input")]).to eq([200, { "offer_id" => "bb22", "note" => "x" }])
      status, reply = request("POST", "/v1/messages", body: anthropic_body)
      expect(status).to eq(400)
      expect(reply.dig("error", "message"))
        .to include("execute_remedy_plan: from_tool_result", "(occurrence 2) matches nothing")
    end

    it "returns scripted provider errors" do
      load_script("responses" => [{ "error" => { "status" => 529, "type" => "overloaded_error" } }])
      expect(request("POST", "/v1/messages", body: anthropic_body))
        .to eq([529, { "type" => "error", "error" => { "type" => "overloaded_error", "message" => "scripted error" } }])
    end

    it "rejects bodies that are not JSON objects" do
      expect(request("POST", "/v1/messages", raw: "[1]").first).to eq(400)
      expect(request("POST", "/v1/chat/completions", raw: "nope").last.dig("error", "message")).to include("not JSON")
      env = Rack::MockRequest.env_for("/v1/messages", method: "POST")
      env.delete("rack.input")
      expect(app.call(env).first).to eq(400)
    end
  end

  describe "Bedrock Converse" do
    let(:path) { "/model/anthropic.claude-haiku-4-5-20251001-v1%3A0/converse" }
    let(:body) { { "messages" => [{ "role" => "user", "content" => [{ "text" => "alert!" }] }] } }

    it "answers on the model's converse path, matching on the model id from the path" do
      match = { "api" => "bedrock", "model" => "anthropic.claude-haiku-4-5-20251001-v1:0", "contains" => "alert!" }
      load_script("responses" => [{ "match" => match, "text" => "ok", "usage" => { "cache_read_tokens" => 7 } }])
      status, reply = request("POST", path, body: body)
      expect(status).to eq(200)
      expect(reply.dig("output", "message", "content")).to eq([{ "text" => "ok" }])
      expect(reply.dig("usage", "cacheReadInputTokens")).to eq(7)
      expect(app.requests.first).to include("api" => "bedrock", "path" => path, "status" => 200)
    end

    it "records which access key signed the request, never the signature or the session token" do
      load_script("responses" => [{ "text" => "ok", "repeat" => true }])
      sigv4 = "AWS4-HMAC-SHA256 Credential=ASIAFAKE000000000001/20261102/us-east-1/bedrock/aws4_request, " \
              "SignedHeaders=host;x-amz-date, Signature=#{'ab' * 32}"
      request("POST", path, body: body, headers: { "HTTP_AUTHORIZATION" => sigv4, "HTTP_X_AMZ_SECURITY_TOKEN" => "t" })
      request("POST", path, body: body, headers: { "HTTP_AUTHORIZATION" => "Bearer secret" })
      expect(app.requests.map { |r| r["headers"] }).to eq(
        [{ "authorization" => "AWS4-HMAC-SHA256 Credential=ASIAFAKE000000000001/20261102/us-east-1/bedrock/" \
                              "aws4_request, SignedHeaders=host;x-amz-date, Signature=[redacted]",
           "x-amz-security-token" => "[redacted]" },
         { "authorization" => "[redacted]" }]
      )
    end

    it "answers unmatched requests and other methods like the other providers" do
      load_script("responses" => [])
      status, reply = request("POST", path, body: body)
      expect(status).to eq(400)
      expect(reply["message"]).to include("no scripted response matches request #1")
      expect(request("GET", path).first).to eq(404)
    end
  end

  describe "holds" do
    before { load_script("responses" => [{ "text" => "released", "hold" => "go" }]) }

    it "answers immediately when the gate is already open" do
      expect(request("POST", "/_fake/gates/go")).to eq([200, { "opened" => "go" }])
      app.open_gate("go")
      expect(request("POST", "/v1/messages", body: anthropic_body).first).to eq(200)
    end

    it "holds the response until the gate opens" do
      waiter = Thread.new { request("POST", "/v1/messages", body: anthropic_body) }
      Thread.pass until app.requests.any?
      expect(app.requests.first).to include("hold" => "go", "status" => nil)
      app.open_gate("go")
      expect(waiter.value.last["content"].first["text"]).to eq("released")
    end

    it "fails the request when the gate never opens" do
      ticks = [0, 0, 10].each
      timed = described_class.new(hold_timeout_ms: 5, clock: -> { ticks.next })
      timed.load(Fleet::Testing::FakeLLM::Script.parse("responses" => [{ "hold" => "never" }]))
      env = Rack::MockRequest.env_for("/v1/messages", method: "POST", input: JSON.generate(anthropic_body))
      status, _headers, chunks = timed.call(env)
      expect(status).to eq(400)
      expect(JSON.parse(chunks.join).dig("error", "message")).to include('gate "never" was not released within 5ms')
    end
  end

  describe "streaming" do
    # Runs a streamed request through the app; returns status, headers and the written body.
    define_method(:stream_request) do |path, body|
      env = Rack::MockRequest.env_for(path, method: "POST", input: JSON.generate(body))
      status, headers, stream_body = app.call(env)
      out = StringIO.new
      stream_body.call(out)
      [status, headers, out.string]
    end

    before { load_script("responses" => [{ "text" => "streamed", "repeat" => true }]) }

    it "streams Anthropic and OpenAI answers when the body says stream: true" do
      status, headers, sse = stream_request("/v1/messages", anthropic_body.merge("stream" => true))
      expect(status).to eq(200)
      expect(headers).to eq("content-type" => "text/event-stream; charset=utf-8", "cache-control" => "no-cache",
                            "transfer-encoding" => "chunked")
      expect(sse).to start_with("event: message_start\n").and include('"text":"streamed"')
      status, _headers, sse = stream_request("/v1/chat/completions", { "model" => "m", "stream" => true })
      expect([status, sse]).to match([200, end_with("data: [DONE]\n\n")])
      expect(app.requests.map { |r| r.slice("api", "status") }).to eq([{ "api" => "anthropic", "status" => 200 },
                                                                       { "api" => "openai", "status" => 200 }])
      expect(app.requests.first["body"]).to include("stream" => true)
    end

    it "answers Bedrock converse-stream with event-stream messages, matching the model from the path" do
      load_script("responses" => [{ "match" => { "model" => "m:1", "api" => "bedrock" }, "text" => "ok" }])
      status, headers, bytes = stream_request("/model/m%3A1/converse-stream", { "messages" => [] })
      expect([status, headers["content-type"]]).to eq([200, "application/vnd.amazon.eventstream"])
      expect(bytes).to include(":event-type", "messageStart", "metadata")
      expect(app.requests.first).to include("api" => "bedrock", "path" => "/model/m%3A1/converse-stream")
    end

    it "answers non-streaming requests as before, whatever the script's stream settings" do
      load_script("responses" => [{ "text" => "whole", "stream" => { "chunk_chars" => 1 } }])
      expect(request("POST", "/v1/messages", body: anthropic_body.merge("stream" => false)).last["content"])
        .to eq([{ "type" => "text", "text" => "whole" }])
    end

    it "keeps scripted errors and unmatched requests as JSON error responses" do
      load_script("responses" => [{ "error" => { "status" => 529, "type" => "overloaded_error" } }])
      expect(request("POST", "/v1/messages", body: anthropic_body.merge("stream" => true)).first).to eq(529)
      expect(request("POST", "/model/m/converse-stream", body: { "messages" => [] }).first).to eq(400)
    end

    it "pauses at the scripted point until the gate opens" do
      load_script("responses" => [{ "text" => "abcdef",
                                    "stream" => { "chunk_chars" => 2, "pause_after_chars" => 2,
                                                  "pause_gate" => "mid" } }])
      env = Rack::MockRequest.env_for("/v1/messages", method: "POST",
                                                      input: JSON.generate(anthropic_body.merge("stream" => true)))
      stream_body = app.call(env).last
      out = StringIO.new
      writer = Thread.new { stream_body.call(out) }
      Thread.pass until out.string.include?('"ab"')
      expect(writer).to be_alive
      expect(out.string).not_to include('"cd"')
      app.open_gate("mid")
      writer.join(5)
      expect(out.string).to include('"cd"', "message_stop")
    end
  end
end

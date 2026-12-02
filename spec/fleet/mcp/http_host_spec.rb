# typed: false
# frozen_string_literal: true

require "logger"
require "net/http"
require "rack/test"
require "stringio"
require "ruby_llm/mcp"
require "fleet/mcp/http_host"

RSpec.describe Fleet::MCP::HttpHost do
  let(:log) { StringIO.new }
  let(:echo) do
    schema = { properties: { m: { type: "string" } }, required: ["m"] }
    MCP::Tool.define(name: "echo", description: "echo", input_schema: schema) do |m:, **_rest|
      MCP::Tool::Response.new([{ type: "text", text: "echo:#{m}" }])
    end
  end
  let(:server) { MCP::Server.new(name: "test", version: "0", tools: [echo]) }
  let(:host) { described_class.new(server, port: 0, logger: Logger.new(log)) }

  it "routes the MCP transport, health and 404s in the rack app" do
    app = host.rack_app
    expect(app.call(Rack::MockRequest.env_for("/health"))[0]).to eq(200)
    expect(app.call(Rack::MockRequest.env_for("/nope"))[0]).to eq(404)
    body = { jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json
    env = Rack::MockRequest.env_for("/mcp", method: "POST", input: body, "CONTENT_TYPE" => "application/json",
                                            "HTTP_ACCEPT" => "application/json, text/event-stream")
    status, _headers, chunks = app.call(env)
    expect(status).to eq(200)
    expect(JSON.parse(chunks.join)["result"]["tools"].map { |h| h["name"] }).to eq(["echo"])
  end

  it "serves streamable HTTP under puma to a ruby_llm-mcp client" do
    WebMock.allow_net_connect!
    host.start
    expect(host.start).to equal(host)
    expect(host.port).not_to eq(0)
    expect(host.url).to eq("http://127.0.0.1:#{host.port}/mcp")
    expect(log.string).to include("listening on #{host.url}")
    expect(Net::HTTP.get(URI("http://127.0.0.1:#{host.port}/health"))).to eq("ok")
    client = RubyLLM::MCP.client(name: "t", transport_type: :streamable, config: { url: host.url })
    expect(client.tool("echo").execute(m: "hi").text).to eq("echo:hi")
    client.stop
  ensure
    host.stop
    host.stop
    WebMock.disable_net_connect!
  end
end

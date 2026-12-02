# typed: false
# frozen_string_literal: true

# The sandbox's MCP client carries the trace to a streamable server: a real ruby_llm-mcp
# client (McpClients) calls a real HttpHost under puma, both traced, and the server's span
# is a child of the client's `tools/call` span.

require "logger"
require "stringio"
require "ruby_llm/mcp"
require "fleet/mcp/http_host"
require "fleet/sandbox/mcp_clients"
require "support/telemetry_helpers"

RSpec.describe Fleet::Sandbox::McpClients, "#call trace propagation" do
  include TelemetryHelpers

  let(:echo) do
    MCP::Tool.define(name: "echo", description: "echo",
                     input_schema: { properties: { m: { type: "string" } }, required: ["m"] }) do |m:, **_rest|
      MCP::Tool::Response.new([{ type: "text", text: "echo:#{m}" }])
    end
  end
  let(:host) do
    Fleet::MCP::HttpHost.new(MCP::Server.new(name: "t", version: "0", tools: [echo]), port: 0,
                                                                                      logger: Logger.new(StringIO.new))
  end

  around do |example|
    WebMock.allow_net_connect!
    example.run
  ensure
    WebMock.disable_net_connect!
  end

  it "sends traceparent with each call, so the server's request spans join the client's trace" do
    host.start
    spec = Fleet::Contracts::McpServerSpec.new(name: "scripts", transport: "streamable", url: host.url)
    pool = described_class.new(servers: [spec], logger: Logger.new(StringIO.new))
    Fleet::Telemetry.span("execute_tool a") { expect(pool.call("scripts", "echo", { "m" => "1" })).to eq("echo:1") }
    Fleet::Telemetry.span("execute_tool b") { expect(pool.call("scripts", "echo", { "m" => "2" })).to eq("echo:2") }
    pool.close
    calls = spans.select { |s| s.name == "tools/call echo" }
    expect(calls.size).to eq(2)
    expect(calls.map(&:trace_id).uniq.size).to eq(2)
    # Every request the client made (the first call also initializes and lists tools) was
    # served under the call that made it, never under a stale one.
    served = spans.select { |s| s.name == "POST" }
    expect(served.map(&:parent_span_id)).to all(satisfy { |id| calls.map(&:span_id).include?(id) })
    calls.each do |call|
      under = served.select { |s| s.parent_span_id == call.span_id }
      expect(under).not_to be_empty
      expect(under.map(&:trace_id).uniq).to eq([call.trace_id])
    end
  ensure
    host.stop
  end
end

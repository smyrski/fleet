# typed: false
# frozen_string_literal: true

# Streamable HTTP MCP server for the spike. Usage: ruby mcp_http_server.rb [port]
require "bundler/setup"
require "rackup"
require "webrick"
require_relative "mcp_tools"

port = (ARGV[0] || 8765).to_i
transport = MCP::Server::Transports::StreamableHTTPTransport.new(
  SpikeMCP.server, stateless: true, enable_json_response: true, dns_rebinding_protection: false
)
Rackup::Server.start(app: transport, Host: "127.0.0.1", Port: port, server: "webrick",
                     environment: "none", AccessLog: [], Logger: WEBrick::Log.new(File::NULL))

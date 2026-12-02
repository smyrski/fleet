# typed: false
# frozen_string_literal: true

require "bundler/setup"
require_relative "mcp_tools"

MCP::Server::Transports::StdioTransport.new(SpikeMCP.server).open

# typed: false
# frozen_string_literal: true

# Platform MCP servers over streamable HTTP (ADR-0009): /mcp/loki, /mcp/notion, ...
Fleet::MCP::Mounts.configured.each { |name, app| mount app, at: "/mcp/#{name}" }

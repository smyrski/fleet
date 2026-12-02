# typed: false
# frozen_string_literal: true

require "mcp"

# Two tiny tools served over both transports in the spike. Shapes mirror what the generated
# per-agent "scripts" server will expose.
module SpikeMCP
  class AddTool < MCP::Tool
    tool_name "add"
    description "Add two integers"
    input_schema(properties: { a: { type: "integer" }, b: { type: "integer" } }, required: %w[a b])

    class << self
      def call(a:, b:, server_context: nil)
        MCP::Tool::Response.new([{ type: "text", text: (a + b).to_s }])
      end
    end
  end

  class EchoTool < MCP::Tool
    tool_name "echo"
    description "Echo a message back"
    input_schema(properties: { message: { type: "string" } }, required: %w[message])

    class << self
      def call(message:, server_context: nil)
        MCP::Tool::Response.new([{ type: "text", text: "echo:#{message}" }])
      end
    end
  end

  def self.server
    MCP::Server.new(name: "fleet-spike", version: "0.0.1", tools: [AddTool, EchoTool])
  end
end

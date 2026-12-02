# typed: false
# frozen_string_literal: true

require "json"
require "mcp"
require "puma"
require "stringio"
require "fleet/mcp/http_host"

module E2E
  # Streamable-HTTP MCP servers on 127.0.0.1 in the spec process, one per name at /<name>,
  # each with a `whoami` tool that answers "server=<name>", or the tools `tools[name]` gives
  # (tool name => the text it answers). Every request is recorded with the server it
  # reached, its JSON-RPC method, its Authorization header and, for tools/call, the tool and
  # its arguments, so a spec can see which credential the sandbox's MCP client presented
  # to which server and which tools actually ran.
  class ProbeMcpServer
    Request = Struct.new(:server, :rpc_method, :authorization, :tool, :arguments, keyword_init: true)

    def initialize(names, tools: {})
      @tools = tools
      @transports = names.to_h { |name| [name, Fleet::MCP::HttpHost.transport(server(name))] }
      @requests = []
      @mutex = Mutex.new
      @puma = nil
    end

    def start
      @puma = Puma::Server.new(method(:call), nil, min_threads: 1, max_threads: 4, log_writer: Puma::LogWriter.null)
      @port = @puma.add_tcp_listener("127.0.0.1", 0).addr[1]
      @puma.run
      self
    end

    def stop
      @puma&.stop(true)
      @puma = nil
    end

    def url_for(name) = "http://127.0.0.1:#{@port}/#{name}"

    def requests = @mutex.synchronize { @requests.dup }

    def call(env)
      name = env["PATH_INFO"].to_s.delete_prefix("/").delete_suffix("/")
      transport = @transports[name]
      return [404, { "content-type" => "text/plain" }, ["not found"]] if transport.nil?

      body = env["rack.input"].read.to_s
      env["rack.input"] = StringIO.new(body)
      record(name, body, env["HTTP_AUTHORIZATION"])
      transport.call(env)
    end

    private

    def record(name, body, authorization)
      parsed = body.empty? ? {} : JSON.parse(body)
      (parsed.is_a?(Array) ? parsed : [parsed]).each do |message|
        params = message["params"].is_a?(Hash) ? message["params"] : {}
        request = Request.new(server: name, rpc_method: message["method"], authorization: authorization,
                              tool: params["name"], arguments: params["arguments"])
        @mutex.synchronize { @requests << request }
      end
    end

    def server(name)
      answers = @tools.fetch(name, { "whoami" => "server=#{name}" })
      tools = answers.map do |tool, text|
        ::MCP::Tool.define(name: tool, description: "Probe tool #{tool}.",
                           input_schema: { type: "object", properties: {} }) do |**_args|
          ::MCP::Tool::Response.new([{ type: "text", text: text }])
        end
      end
      ::MCP::Server.new(name: name, version: "1", tools: tools)
    end
  end
end

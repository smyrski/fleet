# typed: strict
# frozen_string_literal: true

require "logger"
require "sorbet-runtime"
require "mcp"
require "puma"
require "rack"
require "fleet/telemetry"

module Fleet
  module MCP
    # Serves one transport-agnostic MCP::Server over streamable HTTP under an embedded
    # puma (MCP is HTTP-first). Used in the sandbox for the agent-local scripts server on
    # 127.0.0.1:18790/mcp; platform servers mount the same transport inside the Rails app.
    class HttpHost
      extend T::Sig

      DEFAULT_PATH = "/mcp"
      THREADS = 4

      sig { returns(String) }
      attr_reader :host

      sig { returns(String) }
      attr_reader :path

      sig { params(server: ::MCP::Server, host: String, port: Integer, path: String, logger: Logger).void }
      def initialize(server, host: "127.0.0.1", port: 18_790, path: DEFAULT_PATH, logger: Logger.new($stderr))
        @server = server
        @host = host
        @port = port
        @path = path
        @logger = logger
        @puma = T.let(nil, T.nilable(Puma::Server))
        @bound_port = T.let(nil, T.nilable(Integer))
      end

      # The port actually bound (differs from the requested one only when it was 0).
      sig { returns(Integer) }
      def port
        @bound_port || @port
      end

      sig { returns(String) }
      def url
        "http://#{@host}:#{port}#{@path}"
      end

      # Rack app: the MCP transport at `path`, GET /health for readiness, 404 elsewhere.
      sig { returns(T.proc.params(env: T::Hash[String, T.untyped]).returns(T.untyped)) }
      def rack_app
        transport = self.class.transport(@server)
        mcp_path = @path
        lambda do |env|
          case env["PATH_INFO"].to_s
          when "/health" then [200, { "content-type" => "text/plain" }, ["ok"]]
          when mcp_path, "#{mcp_path}/" then transport.call(env)
          else [404, { "content-type" => "text/plain" }, ["not found"]]
          end
        end
      end

      sig { params(server: ::MCP::Server).returns(::MCP::Server::Transports::StreamableHTTPTransport) }
      def self.transport(server)
        # Stateless JSON responses: every call is independent and no SSE stream is held
        # open, which is what a loopback tool server needs. DNS-rebinding protection is a
        # browser defence that would reject the sandbox worker's Host header.
        ::MCP::Server::Transports::StreamableHTTPTransport.new(
          server, stateless: true, enable_json_response: true, dns_rebinding_protection: false
        )
      end

      sig { returns(HttpHost) }
      def start
        return self unless @puma.nil?

        options = { min_threads: 1, max_threads: THREADS, log_writer: Puma::LogWriter.null }
        puma = Puma::Server.new(Telemetry.rack(rack_app, skip: ["/health"]), nil, options)
        listener = puma.add_tcp_listener(@host, @port)
        @bound_port = listener.addr[1]
        puma.run
        @puma = puma
        @logger.info("mcp http host listening on #{url}")
        self
      end

      sig { void }
      def stop
        puma = @puma
        return if puma.nil?

        puma.stop(true)
        @puma = nil
      end
    end
  end
end

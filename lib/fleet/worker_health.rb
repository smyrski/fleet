# typed: strict
# frozen_string_literal: true

require "io/wait"
require "json"
require "logger"
require "socket"
require "sorbet-runtime"

module Fleet
  # Liveness endpoint for the Temporal worker processes (`fleet-brain`, `fleet-control`),
  # which have no HTTP server of their own (deploy/platform/README.md "Platform image").
  # When FLEET_HEALTH_PORT is set, `Worker.boot` starts it once the worker is built (Temporal
  # and the registry are connected) and right before it starts polling, and stops it when
  # the worker returns; a crashed worker exits the process. It answers `GET /healthz` with
  # 200 `{"status":"ok","worker":...}` and anything else with 404, one connection at a time.
  #
  #   FLEET_HEALTH_PORT   port to listen on (the platform image sets 8081); unset: off
  #   FLEET_HEALTH_BIND   address to bind (default 0.0.0.0, so the kubelet can reach it)
  class WorkerHealth
    extend T::Sig

    PORT_ENV = "FLEET_HEALTH_PORT"
    BIND_ENV = "FLEET_HEALTH_BIND"
    PATH = "/healthz"
    # A probe that connects and sends nothing is dropped after this long, so it cannot hold
    # the single serving thread.
    READ_TIMEOUT_SECONDS = 2
    MAX_HEADER_LINES = 100
    MAX_LINE_BYTES = 8192

    sig do
      params(env: T::Hash[String, T.nilable(String)], worker: String, logger: Logger).returns(T.nilable(WorkerHealth))
    end
    def self.start(env:, worker:, logger:)
      port = env[PORT_ENV].to_s.strip
      return nil if port.empty?

      bind = env[BIND_ENV].to_s.strip
      bind = "0.0.0.0" if bind.empty?
      health = new(worker: worker, port: Integer(port, 10), bind: bind).start
      logger.info("#{worker} health check on http://#{bind}:#{health.port}#{PATH}")
      health
    end

    sig { params(worker: String, port: Integer, bind: String, read_timeout: T.any(Float, Integer, Rational)).void }
    def initialize(worker:, port:, bind: "0.0.0.0", read_timeout: READ_TIMEOUT_SECONDS)
      @worker = worker
      @port = port
      @bind = bind
      @read_timeout = read_timeout
      @server = T.let(nil, T.nilable(TCPServer))
      @thread = T.let(nil, T.nilable(Thread))
    end

    sig { returns(T.self_type) }
    def start
      server = TCPServer.new(@bind, @port)
      @server = server
      @thread = Thread.new { serve(server) }
      self
    end

    # The bound port (the real one when started on port 0).
    sig { returns(Integer) }
    def port
      T.must(@server).addr[1]
    end

    sig { void }
    def stop
      @server&.close
      @thread&.join
    end

    private

    sig { params(server: TCPServer).void }
    def serve(server)
      loop do
        client = server.accept
        respond(client)
      end
    rescue IOError, SystemCallError
      # `stop` closed the listening socket under `accept`.
    end

    sig { params(client: TCPSocket).void }
    def respond(client)
      method, path = request_line(client).to_s.split
      status, body = if method == "GET" && path == PATH
                       [200, JSON.generate("status" => "ok", "worker" => @worker)]
                     else
                       [404, JSON.generate("status" => "not_found")]
                     end
      client.write("HTTP/1.1 #{status} #{status == 200 ? 'OK' : 'Not Found'}\r\n" \
                   "Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" \
                   "Connection: close\r\n\r\n#{body}")
    rescue IOError, SystemCallError
      # The probe hung up first; nothing to answer.
    ensure
      client.close
    end

    # Reads the request head (so closing never resets a connection with unread headers) and
    # returns its first line; nil when the client sends nothing in time.
    sig { params(client: TCPSocket).returns(T.nilable(String)) }
    def request_line(client)
      lines = T.let([], T::Array[String])
      while lines.size < MAX_HEADER_LINES && client.wait_readable(@read_timeout)
        line = client.gets("\n", MAX_LINE_BYTES)
        break if line.nil? || line.strip.empty?

        lines << line
      end
      lines.first
    end
  end
end

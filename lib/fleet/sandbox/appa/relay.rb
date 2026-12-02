# typed: strict
# frozen_string_literal: true

require "json"
require "logger"
require "net/http"
require "openssl"
require "puma"
require "uri"
require "sorbet-runtime"
require "fleet/appa_identity"

module Fleet
  module Sandbox
    module Appa
      # The authority relay (ADR-0008): the OpenAPPA runtime may call an external over plain
      # HTTP only on loopback, and its consult names no run, so the policy binds every
      # authority to `http://127.0.0.1:18788/appa/authority` (Fleet::AppaIdentity::RELAY_URL)
      # and the sandbox worker, which shares that loopback with the runtime (one pod; one
      # host locally), serves it here. The relay forwards the consult body unchanged to the
      # gateway's POST /appa/authority with the run's bearer token
      # (`<run>.<HMAC>`, FLEET_APPA_AUTHORITY_TOKEN), and returns the gateway's status, body
      # and approval-request header unchanged, so the runtime reads exactly the gateway's
      # `{version, answer}` (deny_unknown_fields upstream).
      #
      # The relay listens only while this sandbox executes a remedy (`hold`): the runtime
      # consults an authority only inside an `execute_remedy_plan` call, which holds the
      # port until the runtime has answered it. That makes the port a lock. A local host runs
      # one shared runtime whose policy names one relay port for every sandbox, so two
      # concurrent local runs take turns on it, each forwarding with its own run's token
      # while it holds it, rather than one refusing to start. In a pod the port is the pod's
      # own and is always free.
      #
      # While held, the relay notes the approval the gateway reported pending
      # (AppaIdentity::PENDING_STATUS with the request id in AppaIdentity::APPROVAL_HEADER),
      # so the sandbox can report the remedy as awaiting it.
      #
      # The runtime sends no credential of its own (the binding has no `token_env`), so
      # anything that can reach the loopback while the relay is held can ask it too; such a
      # consult can only open an approval request in this run, which a person must still
      # decide. Failures are "no answer" upstream (the call stays blocked, the offer stands):
      # an unconfigured relay answers 503, an unreachable gateway 502.
      class Relay
        extend T::Sig

        # Raised by `hold` when another sandbox kept the port for the whole wait.
        class Busy < StandardError; end

        MAX_BODY_BYTES = 1_048_576
        FORWARDED_HEADERS = T.let(["Content-Type", AppaIdentity::APPROVAL_HEADER].freeze, T::Array[String])
        CLAIM_POLL_MS = 100

        sig { returns(String) }
        attr_reader :host

        # The approval the gateway reported pending during the current (or last) hold.
        sig { returns(T.nilable(String)) }
        attr_reader :pending

        # `clock_ms` is a monotonic millisecond clock and `sleep_ms` sleeps that many
        # milliseconds, both injected so specs need not wait on a busy port.
        sig do
          params(target: T.nilable(String), token: T.nilable(String), host: String, port: Integer,
                 timeout_seconds: Integer, logger: Logger, clock_ms: T.proc.returns(Integer),
                 sleep_ms: T.proc.params(ms: Integer).void).void
        end
        def initialize(target:, token:, host: "127.0.0.1", port: AppaIdentity::RELAY_PORT, # rubocop:disable Metrics/ParameterLists
                       timeout_seconds: AppaIdentity::RELAY_TIMEOUT_SECONDS, logger: Logger.new($stderr),
                       clock_ms: -> { Integer(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)) },
                       sleep_ms: ->(ms) { sleep(Rational(ms, 1000)) })
          @target = T.let(target&.then { |t| URI.parse(t) }, T.nilable(URI::Generic))
          @token = token
          @host = host
          @port = port
          @timeout_seconds = timeout_seconds
          @logger = logger
          @clock_ms = clock_ms
          @sleep_ms = sleep_ms
          @puma = T.let(nil, T.nilable(Puma::Server))
          @bound_port = T.let(nil, T.nilable(Integer))
          @pending = T.let(nil, T.nilable(String))
        end

        sig { returns(Integer) }
        def port
          @bound_port || @port
        end

        sig { returns(String) }
        def url
          "http://#{@host}:#{port}#{AppaIdentity::AUTHORITY_PATH}"
        end

        # POST /appa/authority forwards; GET /health answers ok; anything else is 404/405.
        sig { params(env: T::Hash[String, T.untyped]).returns([Integer, T::Hash[String, String], T::Array[String]]) }
        def call(env)
          path = env["PATH_INFO"].to_s
          method = env["REQUEST_METHOD"].to_s
          return text(200, "ok") if path == "/health" && method == "GET"
          return text(404, "not found") unless path == AppaIdentity::AUTHORITY_PATH
          return text(405, "method not allowed") unless method == "POST"

          body = env["rack.input"].read(MAX_BODY_BYTES + 1).to_s
          return error(413, "consult larger than #{MAX_BODY_BYTES} bytes") if body.bytesize > MAX_BODY_BYTES

          forward(body)
        end

        # Serves the relay while the block runs: claims the port (waiting up to `wait_ms`
        # while another sandbox on this host holds it; Busy after that), runs the block,
        # and releases the port. `pending` starts empty for every hold.
        sig do
          type_parameters(:U).params(wait_ms: Integer, blk: T.proc.returns(T.type_parameter(:U)))
                             .returns(T.type_parameter(:U))
        end
        def hold(wait_ms:, &blk)
          @pending = nil
          claim(wait_ms)
          begin
            blk.call
          ensure
            stop
          end
        end

        # Listens until `stop`; raises Errno::EADDRINUSE when the port is taken.
        sig { returns(Relay) }
        def start
          return self unless @puma.nil?

          puma = Puma::Server.new(method(:call), nil, min_threads: 1, max_threads: 4,
                                                      log_writer: Puma::LogWriter.null)
          @bound_port = puma.add_tcp_listener(@host, @port).addr[1]
          puma.run
          @puma = puma
          @logger.info("appa authority relay listening on #{url}")
          self
        end

        sig { void }
        def stop
          @puma&.stop(true)
          @puma = nil
          @bound_port = nil
        end

        private

        sig { params(wait_ms: Integer).void }
        def claim(wait_ms)
          deadline = @clock_ms.call + wait_ms
          begin
            start
          rescue Errno::EADDRINUSE
            if @clock_ms.call >= deadline
              raise Busy, "the OpenAPPA authority relay port #{@host}:#{@port} stayed busy for #{wait_ms}ms " \
                          "(another sandbox on this host is executing a remedy)"
            end

            @sleep_ms.call(CLAIM_POLL_MS)
            retry
          end
        end

        sig { params(body: String).returns([Integer, T::Hash[String, String], T::Array[String]]) }
        def forward(body)
          target = @target
          token = @token
          return error(503, "the authority relay has no gateway URL or run token") if target.nil? || token.nil?

          response = http(target).post(target.path.to_s, body, "Content-Type" => "application/json",
                                                               "Accept" => "application/json",
                                                               "Authorization" => "Bearer #{token}")
          @logger.info("appa authority consult -> gateway HTTP #{response.code}")
          headers = FORWARDED_HEADERS.to_h { |name| [name.downcase, response[name]] }.compact
          request_id = response[AppaIdentity::APPROVAL_HEADER]
          @pending = request_id if response.code == AppaIdentity::PENDING_STATUS.to_s && request_id
          [Integer(response.code), headers, [response.body.to_s]]
        rescue SystemCallError, IOError, Timeout::Error, Net::HTTPExceptions, OpenSSL::SSL::SSLError => e
          @logger.warn("appa authority consult: gateway unreachable: #{e.class}: #{e.message}")
          error(502, "gateway unreachable: #{e.class}")
        end

        sig { params(target: URI::Generic).returns(Net::HTTP) }
        def http(target)
          connection = Net::HTTP.new(target.host.to_s, target.port)
          connection.use_ssl = target.scheme == "https"
          connection.open_timeout = 10
          connection.read_timeout = @timeout_seconds
          connection
        end

        sig { params(status: Integer, body: String).returns([Integer, T::Hash[String, String], T::Array[String]]) }
        def text(status, body)
          [status, { "content-type" => "text/plain" }, [body]]
        end

        sig { params(status: Integer, message: String).returns([Integer, T::Hash[String, String], T::Array[String]]) }
        def error(status, message)
          [status, { "content-type" => "application/json" }, [JSON.generate({ "error" => message })]]
        end
      end
    end
  end
end

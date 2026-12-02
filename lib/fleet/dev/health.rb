# typed: strict
# frozen_string_literal: true

require "net/http"
require "socket"
require "uri"
require "sorbet-runtime"
require "fleet/dev/config"
require "fleet/dev/ports"

module Fleet
  module Dev
    # Waits for a service to answer, polling a probe until it returns true or the timeout
    # passes. Integer milliseconds throughout; the clock and the pause are replaceable.
    class Health
      extend T::Sig

      Probe = T.type_alias { T.proc.returns(T::Boolean) }
      Clock = T.type_alias { T.proc.returns(Integer) }
      Sleeper = T.type_alias { T.proc.params(ms: Integer).void }

      MONOTONIC = T.let(-> { Integer(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)) }, Clock)
      SLEEP = T.let(->(ms) { sleep(Rational(ms, 1000)) }, Sleeper)

      sig { params(timeout_ms: Integer, interval_ms: Integer, clock: Clock, sleeper: Sleeper).void }
      def initialize(timeout_ms: 180_000, interval_ms: 500, clock: MONOTONIC, sleeper: SLEEP)
        @timeout_ms = timeout_ms
        @interval_ms = interval_ms
        @clock = clock
        @sleeper = sleeper
      end

      # Polls `probe` until it is true; raises an Error naming `what` after the timeout. A
      # probe that raises counts as not ready yet, except with a Fleet::Dev::Error, which
      # ends the wait (a supervised process died, or Ctrl-C).
      sig { params(what: String, probe: Probe).void }
      def wait(what, &probe)
        deadline = @clock.call + @timeout_ms
        loop do
          return if ready?(probe)
          raise Error, "timed out after #{@timeout_ms}ms waiting for #{what}" if @clock.call >= deadline

          @sleeper.call(@interval_ms)
        end
      end

      # Something accepts connections on 127.0.0.1:port.
      sig { params(port: Integer).returns(Probe) }
      def self.tcp(port) = -> { Ports::LISTENING.call(port) }

      # GET answers 2xx (with HTTP Basic when a password is given).
      sig { params(url: String, password: T.nilable(String)).returns(Probe) }
      def self.http(url, password: nil)
        lambda do
          uri = URI(url)
          request = Net::HTTP::Get.new(uri)
          request.basic_auth("dev", password) if password
          response = Net::HTTP.start(uri.host, uri.port, open_timeout: 2, read_timeout: 5) { |h| h.request(request) }
          response.is_a?(Net::HTTPSuccess)
        end
      end

      # Postgres accepts a query (the port opens before initdb finishes).
      sig { params(url: String).returns(Probe) }
      def self.postgres(url)
        lambda do
          require "pg"
          connection = PG.connect(url)
          begin
            connection.exec("SELECT 1")
            true
          ensure
            connection.close
          end
        end
      end

      # Temporal's frontend accepts a client.
      sig { params(address: String).returns(Probe) }
      def self.temporal(address)
        lambda do
          require "temporalio/client"
          Temporalio::Client.connect(address, "default")
          true
        end
      end

      private

      sig { params(probe: Probe).returns(T::Boolean) }
      def ready?(probe)
        probe.call
      rescue Error
        raise
      rescue StandardError, LoadError
        false
      end
    end
  end
end

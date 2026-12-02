# typed: strict
# frozen_string_literal: true

require "opentelemetry"
require "opentelemetry/common"
require "fleet/telemetry"

module Fleet
  module Telemetry
    # A server span per HTTP request, continuing the caller's W3C trace context: the
    # gateway's webhooks and API, the Rails-mounted MCP servers, and the sandbox's scripts
    # server. Named `<METHOD>` with the path as `url.path` (never the query string, which
    # may carry tokens) and the status as `http.response.status_code`; 5xx answers are
    # errors. Paths in `skip` (health checks) are not traced.
    class RackMiddleware
      extend T::Sig

      sig { params(app: T.untyped, skip: T::Array[String]).void }
      def initialize(app, skip: [])
        @app = app
        @skip = skip
      end

      sig { params(env: T::Hash[String, T.untyped]).returns(T.untyped) }
      def call(env)
        path = env["PATH_INFO"].to_s
        return @app.call(env) if @skip.include?(path)

        context = ::OpenTelemetry.propagation.extract(env, getter: ::OpenTelemetry::Common::Propagation.rack_env_getter)
        ::OpenTelemetry::Context.with_current(context) { traced(env, path) }
      end

      private

      sig { params(env: T::Hash[String, T.untyped], path: String).returns(T.untyped) }
      def traced(env, path)
        method = env["REQUEST_METHOD"].to_s
        attributes = { "http.request.method" => method, "url.path" => path }
        Telemetry.span(method, kind: :server, attributes: attributes) do |span|
          response = @app.call(env)
          status = response.first.to_i
          span.set({ "http.response.status_code" => status })
          span.error("HTTP #{status}") if status >= 500
          response
        end
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/version"
require "fleet/telemetry/attributes"
require "fleet/telemetry/span"

module Fleet
  # OpenTelemetry tracing (design §17): one trace per run, from gateway admission through
  # the workflow, its activities, the sandbox and the MCP servers it calls.
  #
  # Tracing is off unless the process environment names an OTLP endpoint
  # (OTEL_EXPORTER_OTLP_ENDPOINT or OTEL_EXPORTER_OTLP_TRACES_ENDPOINT) or sets
  # FLEET_OTEL=1 (the exporter's default, http://localhost:4318); FLEET_OTEL=0 turns it
  # off whatever else is set. Each process entrypoint calls `setup` once with its service
  # name; until then, and when it is off, every helper here is a no-op and the
  # OpenTelemetry gems are never loaded (the CLI never loads them).
  #
  # Spans are made only through these helpers, whose attributes go through
  # Telemetry::Attributes (an allowlist of key prefixes, integers instead of floats, and
  # Fleet::Redaction on every string). Context crosses processes in Temporal headers (the
  # SDK's TracingInterceptor) and in W3C `traceparent` headers on HTTP.
  module Telemetry
    extend T::Sig

    ENDPOINT_ENV = %w[OTEL_EXPORTER_OTLP_TRACES_ENDPOINT OTEL_EXPORTER_OTLP_ENDPOINT].freeze
    FLAG_ENV = "FLEET_OTEL"
    INSTRUMENTATION = "fleet"
    # W3C trace context headers, the only ones Fleet propagates.
    PROPAGATED = %w[traceparent tracestate].freeze
    # Settings `sandbox_env` passes on (plus every OTEL_BSP_* batch setting).
    FORWARDED = T.let((ENDPOINT_ENV + %w[FLEET_OTEL OTEL_EXPORTER_OTLP_COMPRESSION OTEL_EXPORTER_OTLP_TIMEOUT
                                         OTEL_TRACES_SAMPLER OTEL_TRACES_SAMPLER_ARG OTEL_RESOURCE_ATTRIBUTES]).freeze,
                      T::Array[String])

    Env = T.type_alias { T::Hash[String, T.nilable(String)] }

    @tracer = T.let(nil, T.untyped)
    @provider = T.let(nil, T.untyped)

    class << self
      extend T::Sig

      sig { params(env: Env).returns(T::Boolean) }
      def enabled?(env)
        flag = env[FLAG_ENV].to_s.strip
        return %w[1 true].include?(flag.downcase) unless flag.empty?

        ENDPOINT_ENV.any? { |name| !env[name].to_s.strip.empty? }
      end

      # The tracing settings a sandbox inherits from control, so a sandbox pod exports where
      # control does (local sandboxes inherit control's whole environment anyway). Exporter
      # headers and certificate paths stay behind: headers may carry a collector credential,
      # and nothing an agent runs may read one. Sandboxes export unauthenticated, to an
      # in-cluster collector.
      sig { params(env: Env).returns(T::Hash[String, String]) }
      def sandbox_env(env)
        env.each_with_object({}) do |(name, value), out|
          out[name] = value if !value.nil? && (FORWARDED.include?(name) || name.start_with?("OTEL_BSP_"))
        end
      end

      sig { returns(T::Boolean) }
      def active? = !@tracer.nil?

      # Installs the OpenTelemetry SDK for this process with a batching OTLP/HTTP exporter
      # (configured by the standard OTEL_EXPORTER_OTLP_* variables) and flushes it at exit.
      # `exporter` replaces OTLP with a synchronous exporter (specs pass the SDK's in-memory
      # one). Returns whether tracing is on; a second call keeps the first setup.
      sig { params(service_name: String, env: Env, exporter: T.untyped).returns(T::Boolean) }
      def setup(service_name:, env: ENV.to_h, exporter: nil) # rubocop:disable Naming/PredicateMethod -- a setup that reports whether it is on
        return true if active?
        return false if exporter.nil? && !enabled?(env)

        require "opentelemetry/sdk"
        processor = exporter ? ::OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(exporter) : otlp_processor
        ::OpenTelemetry::SDK.configure do |c|
          c.service_name = service_name
          c.service_version = Fleet::VERSION
          c.add_span_processor(processor)
        end
        @provider = ::OpenTelemetry.tracer_provider
        @tracer = @provider.tracer(INSTRUMENTATION, Fleet::VERSION)
        at_exit { shutdown } if exporter.nil?
        true
      end

      # Flushes and stops the exporter; tracing is off afterwards (specs reset with it).
      sig { void }
      def shutdown
        provider = @provider
        @tracer = nil
        @provider = nil
        provider&.shutdown
      end

      # The SDK tracer, nil while tracing is off.
      sig { returns(T.untyped) }
      attr_reader :tracer

      # Runs the block in a child span of the current context. The span records an exception
      # the block raises and is marked as an error.
      sig do
        type_parameters(:R)
          .params(name: String, attributes: Attributes::Map, kind: Symbol,
                  blk: T.proc.params(span: Span).returns(T.type_parameter(:R)))
          .returns(T.type_parameter(:R))
      end
      def span(name, attributes: {}, kind: :internal, &blk)
        current = @tracer
        return blk.call(Span::NONE) if current.nil?

        current.in_span(name, attributes: Attributes.clean(attributes), kind: kind) { |otel| blk.call(Span.new(otel)) }
      end

      # Runs the block in the root span of a new trace, linked to the current span (the HTTP
      # request that admitted it): a webhook that starts several runs still gives each its
      # own trace (design §17: one trace per root run).
      sig do
        type_parameters(:R)
          .params(name: String, attributes: Attributes::Map, kind: Symbol,
                  blk: T.proc.params(span: Span).returns(T.type_parameter(:R)))
          .returns(T.type_parameter(:R))
      end
      def root_span(name, attributes: {}, kind: :server, &blk)
        current = @tracer
        return blk.call(Span::NONE) if current.nil?

        parent = ::OpenTelemetry::Trace.current_span.context
        links = parent.valid? ? [::OpenTelemetry::Trace::Link.new(parent)] : nil
        otel = current.start_root_span(name, attributes: Attributes.clean(attributes), links: links, kind: kind)
        ::OpenTelemetry::Trace.with_span(otel) { blk.call(Span.new(otel)) }
      rescue Exception => e # rubocop:disable Lint/RescueException -- recorded and re-raised, as in_span does
        otel&.record_exception(e)
        otel&.status = ::OpenTelemetry::Trace::Status.error("Unhandled exception of type: #{e.class}")
        raise
      ensure
        otel&.finish
      end

      # Writes the current trace context into `headers` as W3C `traceparent`/`tracestate`,
      # replacing any left from an earlier call (the hash may be reused across requests).
      sig { params(headers: T::Hash[String, String]).returns(T::Hash[String, String]) }
      def inject(headers)
        PROPAGATED.each { |name| headers.delete(name) }
        ::OpenTelemetry.propagation.inject(headers) if active?
        headers
      end

      # The task, run under the caller's trace context: for work handed to another thread,
      # which starts with an empty context. The task itself while tracing is off.
      sig { params(task: T.proc.returns(T.untyped)).returns(T.proc.returns(T.untyped)) }
      def carry(task)
        return task unless active?

        context = ::OpenTelemetry::Context.current
        -> { ::OpenTelemetry::Context.with_current(context) { task.call } }
      end

      # Temporal client interceptors: the SDK's TracingInterceptor (client, workflow and
      # activity spans, context in Temporal headers) and Fleet's run-id tagging of activity
      # spans. Worker interceptors come from the client, so every connect passes these.
      sig { returns(T::Array[T.untyped]) }
      def temporal_interceptors
        current = @tracer
        return [] if current.nil?

        require "temporalio/contrib/open_telemetry"
        require "fleet/telemetry/activity_tags"
        [::Temporalio::Contrib::OpenTelemetry::TracingInterceptor.new(current), ActivityTags.new]
      end

      # The Rack app wrapped in a server span per request (W3C context extracted), or the app
      # itself while tracing is off.
      sig { params(app: T.untyped, skip: T::Array[String]).returns(T.untyped) }
      def rack(app, skip: [])
        return app unless active?

        require "fleet/telemetry/rack_middleware"
        RackMiddleware.new(app, skip: skip)
      end

      private

      sig { returns(T.untyped) }
      def otlp_processor
        require "opentelemetry/exporter/otlp"
        ::OpenTelemetry::SDK::Trace::Export::BatchSpanProcessor.new(::OpenTelemetry::Exporter::OTLP::Exporter.new)
      end
    end
  end
end

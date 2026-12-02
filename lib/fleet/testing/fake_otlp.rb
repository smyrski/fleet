# typed: strict
# frozen_string_literal: true

require "json"
require "uri"
require "zlib"
require "sorbet-runtime"
require "opentelemetry/exporter/otlp"

module Fleet
  module Testing
    # A Rack stand-in for an OpenTelemetry Collector's OTLP/HTTP traces receiver in
    # end-to-end tests (docs/e2e.md): every process exports to it through the standard
    # OTEL_EXPORTER_OTLP_ENDPOINT, and specs read the spans back as JSON.
    #
    #   POST /v1/traces   an ExportTraceServiceRequest, protobuf (gzip or not), the encoding
    #                     the Ruby exporter sends; answered with an empty response
    #
    # Control endpoints, used by specs:
    #   GET  /_fake/spans     {"spans": [...]}, oldest first; ?trace_id=<hex> narrows to one
    #                         trace. Each span: service, trace_id, span_id, parent_span_id
    #                         (hex, "" for a root), name, kind, start_ns, end_ns, status
    #                         (unset | ok | error), attributes (plain JSON values), links
    #                         (span ids).
    #   POST /_fake/reset     forget every span
    #   GET  /_fake/health
    module FakeOtlp
      class App
        extend T::Sig

        Env = T.type_alias { T::Hash[String, T.untyped] }
        RackResponse = T.type_alias { [Integer, T::Hash[String, String], T::Array[String]] }
        Span = T.type_alias { T::Hash[String, T.untyped] }

        Proto = ::Opentelemetry::Proto

        sig { void }
        def initialize
          @mutex = T.let(Mutex.new, Mutex)
          @spans = T.let([], T::Array[Span])
        end

        sig { params(trace_id: T.nilable(String)).returns(T::Array[Span]) }
        def spans(trace_id: nil)
          all = @mutex.synchronize { @spans.dup }
          trace_id ? all.select { |s| s["trace_id"] == trace_id } : all
        end

        sig { params(env: Env).returns(RackResponse) }
        def call(env)
          method = env["REQUEST_METHOD"].to_s
          path = env["PATH_INFO"].to_s
          return control(method, path, env) if path.start_with?("/_fake/")
          return json(404, { "error" => "fake-otlp: no route for #{method} #{path}" }) unless
            method == "POST" && path == "/v1/traces"

          export(env)
        end

        private

        sig { params(env: Env).returns(RackResponse) }
        def export(env)
          body = T.unsafe(env["rack.input"]).read.to_s
          body = Zlib.gunzip(body) if env["HTTP_CONTENT_ENCODING"] == "gzip"
          request = T.unsafe(Proto::Collector::Trace::V1::ExportTraceServiceRequest).decode(body)
          received = request.resource_spans.flat_map { |resource| resource_spans(resource) }
          @mutex.synchronize { @spans.concat(received) }
          response = T.unsafe(Proto::Collector::Trace::V1::ExportTraceServiceResponse).encode(
            Proto::Collector::Trace::V1::ExportTraceServiceResponse.new
          )
          [200, { "content-type" => "application/x-protobuf" }, [response]]
        rescue StandardError => e # Google::Protobuf::ParseError, which the gem RBI does not declare
          json(400, { "error" => "fake-otlp: #{e.message}" })
        end

        sig { params(resource: T.untyped).returns(T::Array[Span]) }
        def resource_spans(resource)
          service = resource.resource && attributes(resource.resource.attributes)["service.name"]
          resource.scope_spans.flat_map(&:spans).map { |span| span_hash(span, service) }
        end

        sig { params(span: T.untyped, service: T.untyped).returns(Span) }
        def span_hash(span, service)
          { "service" => service, "trace_id" => hex(span.trace_id), "span_id" => hex(span.span_id),
            "parent_span_id" => hex(span.parent_span_id), "name" => span.name,
            "kind" => enum(span.kind, "SPAN_KIND_"), "start_ns" => span.start_time_unix_nano,
            "end_ns" => span.end_time_unix_nano,
            "status" => span.status ? enum(span.status.code, "STATUS_CODE_") : "unset",
            "attributes" => attributes(span.attributes), "links" => span.links.map { |l| hex(l.span_id) } }
        end

        sig { params(list: T.untyped).returns(T::Hash[String, T.untyped]) }
        def attributes(list)
          list.to_h { |kv| [kv.key, value(kv.value)] }
        end

        sig { params(any: T.untyped).returns(T.untyped) }
        def value(any)
          return nil if any.nil?

          case any.value
          when :array_value then any.array_value.values.map { |v| value(v) }
          when :kvlist_value then attributes(any.kvlist_value.values)
          when nil then nil
          else any.public_send(any.value)
          end
        end

        # :SPAN_KIND_SERVER => "server", :STATUS_CODE_ERROR => "error".
        sig { params(symbol: T.untyped, prefix: String).returns(String) }
        def enum(symbol, prefix) = symbol.to_s.delete_prefix(prefix).downcase

        sig { params(bytes: String).returns(String) }
        def hex(bytes) = bytes.unpack1("H*").to_s

        sig { params(method: String, path: String, env: Env).returns(RackResponse) }
        def control(method, path, env)
          case [method, path]
          when ["GET", "/_fake/spans"]
            trace_id = URI.decode_www_form(env["QUERY_STRING"].to_s).to_h["trace_id"]
            json(200, { "spans" => spans(trace_id: trace_id) })
          when ["POST", "/_fake/reset"]
            @mutex.synchronize { @spans = [] }
            json(200, { "reset" => true })
          when ["GET", "/_fake/health"] then json(200, { "ok" => true, "spans" => @spans.size })
          else json(404, { "error" => "fake-otlp: no route for #{method} #{path}" })
          end
        end

        sig { params(status: Integer, body: T.untyped).returns(RackResponse) }
        def json(status, body)
          [status, { "content-type" => "application/json" }, [JSON.generate(body)]]
        end
      end
    end
  end
end

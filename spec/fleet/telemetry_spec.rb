# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/telemetry"
require "support/telemetry_helpers"

RSpec.describe Fleet::Telemetry do
  describe ".enabled?" do
    it "is on with an OTLP endpoint or FLEET_OTEL=1, and FLEET_OTEL=0 wins" do
      expect(described_class.enabled?({})).to be(false)
      expect(described_class.enabled?({ "OTEL_EXPORTER_OTLP_ENDPOINT" => " " })).to be(false)
      expect(described_class.enabled?({ "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://collector:4318" })).to be(true)
      expect(described_class.enabled?({ "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => "http://c/v1/traces" })).to be(true)
      expect(described_class.enabled?({ "FLEET_OTEL" => "1" })).to be(true)
      expect(described_class.enabled?({ "FLEET_OTEL" => "TRUE" })).to be(true)
      expect(described_class.enabled?({ "FLEET_OTEL" => "0",
                                        "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://c" })).to be(false)
    end
  end

  context "when tracing is off" do
    it "runs blocks with the no-op span and leaves everything else alone" do
      expect(described_class.setup(service_name: "x", env: {})).to be(false)
      expect(described_class.active?).to be(false)
      expect(described_class.tracer).to be_nil
      expect(described_class.span("s") { |span| span }).to be(Fleet::Telemetry::Span::NONE)
      expect(described_class.root_span("r", &:recording?)).to be(false)
      expect(described_class.inject({ "traceparent" => "stale", "a" => "b" })).to eq({ "a" => "b" })
      expect(described_class.temporal_interceptors).to eq([])
      task = -> { 1 }
      expect(described_class.carry(task)).to be(task)
      app = ->(_env) { [200, {}, []] }
      expect(described_class.rack(app)).to be(app)
    end
  end

  context "with the OTLP exporter from the environment" do
    after { described_class.shutdown }

    it "installs a batching OTLP exporter once and keeps the first setup" do
      env = { "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://127.0.0.1:9" }
      expect(described_class.setup(service_name: "fleet-a", env: env)).to be(true)
      tracer = described_class.tracer
      expect(described_class.setup(service_name: "fleet-b", env: env)).to be(true)
      expect(described_class.tracer).to be(tracer)
      processors = OpenTelemetry.tracer_provider.instance_variable_get(:@span_processors)
      expect(processors.map(&:class)).to eq([OpenTelemetry::SDK::Trace::Export::BatchSpanProcessor])
    end
  end

  context "when tracing is on" do
    include TelemetryHelpers

    it "makes child spans with cleaned attributes and records errors" do
      described_class.span("outer", attributes: { "fleet.run_id" => "run_1", "prompt" => "x" }) do |outer|
        outer.set({ "fleet.cost.usd_micros" => 12, "fleet.ratio" => 0.5 })
        expect { described_class.span("inner") { raise ArgumentError, "boom" } }.to raise_error(ArgumentError)
      end
      outer = span_named("outer")
      inner = span_named("inner")
      expect(outer.attributes).to eq({ "fleet.run_id" => "run_1", "fleet.cost.usd_micros" => 12 })
      expect(inner.parent_span_id).to eq(outer.span_id)
      expect(inner.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
      expect(outer.resource.attribute_enumerator.to_h).to include("service.name" => "fleet-spec")
    end

    it "starts a root span in a new trace, linked to the request that admitted it" do
      described_class.span("POST", kind: :server) do
        described_class.root_span("fleet.run.admit", attributes: { "fleet.agent" => "t/a" }) do |span|
          span.set({ "fleet.run_id" => "run_1" })
          described_class.span("child") { nil }
        end
      end
      request = span_named("POST")
      root = span_named("fleet.run.admit")
      expect(root.trace_id).not_to eq(request.trace_id)
      expect(root.parent_span_id).to eq(OpenTelemetry::Trace::INVALID_SPAN_ID)
      expect(root.links.map { |l| l.span_context.span_id }).to eq([request.span_id])
      expect(root.kind).to eq(:server)
      expect(span_named("child").trace_id).to eq(root.trace_id)
    end

    it "makes an unlinked root without a current span and records a failure" do
      expect { described_class.root_span("r") { raise "nope" } }.to raise_error(RuntimeError, "nope")
      root = span_named("r")
      expect(root.links).to be_nil
      expect(root.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
      expect(root.events.map(&:name)).to eq(["exception"])
    end

    it "injects W3C context into headers, replacing stale values" do
      headers = { "traceparent" => "00-stale", "tracestate" => "x=1", "Authorization" => "Bearer abc" }
      described_class.span("call") { described_class.inject(headers) }
      call = span_named("call")
      expect(headers["traceparent"]).to eq("00-#{hex(call.trace_id)}-#{hex(call.span_id)}-01")
      expect(headers).not_to have_key("tracestate")
      expect(headers["Authorization"]).to eq("Bearer abc")
    end

    it "carries the caller's context into another thread" do
      described_class.span("call") do
        task = described_class.carry(-> { described_class.span("in thread") { nil } })
        Thread.new { task.call }.join
      end
      expect(span_named("in thread").parent_span_id).to eq(span_named("call").span_id)
    end

    it "returns the Temporal tracing interceptor and the run-id tagger" do
      interceptors = described_class.temporal_interceptors
      expect(interceptors.map(&:class))
        .to eq([Temporalio::Contrib::OpenTelemetry::TracingInterceptor, Fleet::Telemetry::ActivityTags])
    end

    it "wraps a Rack app" do
      expect(described_class.rack(->(_env) { [200, {}, []] }, skip: ["/healthz"]))
        .to be_a(Fleet::Telemetry::RackMiddleware)
    end
  end
end

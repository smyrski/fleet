# typed: false
# frozen_string_literal: true

require "opentelemetry/sdk"
require "fleet/telemetry"

# Tracing on for one example, into the SDK's in-memory exporter (`spans` reads what was
# finished); off again afterwards so no other spec traces.
module TelemetryHelpers
  def self.included(base)
    base.let(:span_exporter) { OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new }
    base.before { Fleet::Telemetry.setup(service_name: "fleet-spec", exporter: span_exporter) }
    base.after { Fleet::Telemetry.shutdown }
  end

  def spans = span_exporter.finished_spans

  def span_named(name)
    spans.find { |s| s.name == name } or raise "no span #{name.inspect} in #{spans.map(&:name)}"
  end

  def hex(id) = id.unpack1("H*")
end

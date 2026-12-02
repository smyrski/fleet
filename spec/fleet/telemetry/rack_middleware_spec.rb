# typed: false
# frozen_string_literal: true

require "spec_helper"
require "rack/mock"
require "fleet/telemetry"
require "support/telemetry_helpers"

RSpec.describe "Fleet::Telemetry::RackMiddleware" do
  include TelemetryHelpers

  let(:status) { 200 }
  let(:app) do
    Fleet::Telemetry.rack(lambda { |_env|
      Fleet::Telemetry.span("handler") { nil }
      [status, { "content-type" => "text/plain" }, ["ok"]]
    }, skip: ["/healthz"])
  end

  it "continues the caller's W3C trace in a server span with the method, path and status" do
    parent = "00-#{'a' * 32}-#{'b' * 16}-01"
    response = Rack::MockRequest.new(app).post("/webhooks/x?token=secret", "HTTP_TRACEPARENT" => parent)
    expect(response.status).to eq(200)
    server = span_named("POST")
    expect(hex(server.trace_id)).to eq("a" * 32)
    expect(hex(server.parent_span_id)).to eq("b" * 16)
    expect(server.kind).to eq(:server)
    expect(server.attributes).to eq({ "http.request.method" => "POST", "url.path" => "/webhooks/x",
                                      "http.response.status_code" => 200 })
    expect(span_named("handler").parent_span_id).to eq(server.span_id)
  end

  context "when the app answers 5xx" do
    let(:status) { 503 }

    it "marks the span failed" do
      Rack::MockRequest.new(app).get("/runs/1")
      expect(span_named("GET").status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
    end
  end

  it "does not trace skipped paths" do
    Rack::MockRequest.new(app).get("/healthz")
    expect(spans.map(&:name)).to eq(["handler"])
  end
end

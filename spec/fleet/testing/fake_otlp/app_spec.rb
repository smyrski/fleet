# typed: false
# frozen_string_literal: true

require "json"
require "zlib"
require "rack"
require "rack/mock"
require "fleet/telemetry"
require "fleet/testing/fake_otlp"

RSpec.describe Fleet::Testing::FakeOtlp::App do
  subject(:app) { described_class.new }

  let(:url) { "http://otlp.test/v1/traces" }

  define_method(:request) do |method, path, input: "", headers: {}|
    status, _headers, chunks = app.call(Rack::MockRequest.env_for(path, method: method, input: input, **headers))
    [status, chunks.join]
  end

  after { Fleet::Telemetry.shutdown }

  it "decodes what the real OTLP exporter sends, gzip or not" do
    stub_request(:post, url).to_rack(app)
    %w[none gzip].each do |compression|
      Fleet::Telemetry.shutdown
      exporter = OpenTelemetry::Exporter::OTLP::Exporter.new(endpoint: url, compression: compression)
      Fleet::Telemetry.setup(service_name: "fleet-spec", exporter: exporter)
      Fleet::Telemetry.span("parent", kind: :server) do
        Fleet::Telemetry.span("chat m", kind: :client,
                                        attributes: { "gen_ai.usage.input_tokens" => 12, "fleet.ok" => true,
                                                      "gen_ai.response.finish_reasons" => ["end_turn"] }) do |span|
          span.error("boom")
        end
      end
    end
    spans = JSON.parse(request("GET", "/_fake/spans")[1])["spans"]
    expect(spans.map { |s| s["name"] }).to eq(["chat m", "parent", "chat m", "parent"])
    child, parent = spans.first(2)
    expect(child).to include("service" => "fleet-spec", "kind" => "client", "status" => "error",
                             "parent_span_id" => parent["span_id"], "trace_id" => parent["trace_id"], "links" => [])
    expect(child["attributes"]).to eq("gen_ai.usage.input_tokens" => 12, "fleet.ok" => true,
                                      "gen_ai.response.finish_reasons" => ["end_turn"])
    expect(parent).to include("kind" => "server", "status" => "unset", "parent_span_id" => "")
    expect(child["end_ns"]).to be >= child["start_ns"]
    narrowed = JSON.parse(request("GET", "/_fake/spans?trace_id=#{parent['trace_id']}")[1])["spans"]
    expect(narrowed.map { |s| s["name"] }).to eq(["chat m", "parent"])
  end

  it "decodes nested and empty attribute values" do
    proto = Opentelemetry::Proto
    any = proto::Common::V1::AnyValue
    kv = proto::Common::V1::KeyValue
    attributes = [kv.new(key: "list", value: any.new(kvlist_value: proto::Common::V1::KeyValueList.new(
      values: [kv.new(key: "n", value: any.new(int_value: 3))]
    ))), kv.new(key: "empty", value: any.new), kv.new(key: "missing")]
    link = proto::Trace::V1::Span::Link.new(trace_id: "\x01" * 16, span_id: "\x03" * 8)
    span = proto::Trace::V1::Span.new(trace_id: "\x01" * 16, span_id: "\x02" * 8, name: "s", attributes: attributes,
                                      links: [link])
    resource = proto::Trace::V1::ResourceSpans.new(scope_spans: [proto::Trace::V1::ScopeSpans.new(spans: [span])])
    request_class = proto::Collector::Trace::V1::ExportTraceServiceRequest
    body = request_class.encode(request_class.new(resource_spans: [resource]))
    expect(request("POST", "/v1/traces", input: body).first).to eq(200)
    expect(app.spans.first).to include("service" => nil, "status" => "unset", "links" => ["03" * 8],
                                       "attributes" => { "list" => { "n" => 3 }, "empty" => nil, "missing" => nil })
  end

  it "rejects bad bodies and unknown routes, and resets" do
    expect(request("POST", "/v1/traces", input: "\xFF\xFF\xFF").first).to eq(400)
    expect(request("POST", "/v1/logs").first).to eq(404)
    expect(request("GET", "/_fake/nope").first).to eq(404)
    expect(JSON.parse(request("GET", "/_fake/health")[1])).to eq("ok" => true, "spans" => 0)
    expect(JSON.parse(request("POST", "/_fake/reset")[1])).to eq("reset" => true)
  end
end

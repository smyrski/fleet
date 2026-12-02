# typed: false
# frozen_string_literal: true

require "json"
require "rack"
require "rack/mock"
require "fleet/siem"
require "fleet/testing/fake_siem"

RSpec.describe Fleet::Testing::FakeSiem::App do
  subject(:app) { described_class.new }

  define_method(:request) do |method, path, input: ""|
    status, _headers, chunks = app.call(Rack::MockRequest.env_for(path, method: method, input: input))
    [status, JSON.parse(chunks.join)]
  end

  it "keeps what the real sink sends, refuses while down, and accepts again" do
    stub_request(:post, "http://siem.test/ingest").to_rack(app)
    sink = Fleet::Siem::HttpSink.new(url: "http://siem.test/ingest")
    sink.deliver([{ "id" => 1, "kind" => "approval.requested" }, { "id" => 2, "kind" => "approval.decided" }])
    expect(request("PUT", "/_fake/mode", input: '{"status": 503}')).to eq([200, { "status" => 503 }])
    expect { sink.deliver([{ "id" => 3 }]) }.to raise_error(Fleet::Siem::HttpSink::Error, /503/)
    request("PUT", "/_fake/mode", input: '{"status": 200}')
    sink.deliver([{ "id" => 3 }])
    events = request("GET", "/_fake/events")[1]
    expect(events["events"].map { |e| e["id"] }).to eq([1, 2, 3])
    expect(events["batches"]).to eq([{ "idempotency_key" => "fleet-audit-1-2", "ids" => [1, 2] },
                                     { "idempotency_key" => "fleet-audit-3-3", "ids" => [3] }])
    expect(events["refused"]).to eq(1)
  end

  it "rejects bad bodies and unknown routes, and resets" do
    expect(request("POST", "/ingest", input: "{nope\n").first).to eq(400)
    expect(request("POST", "/elsewhere").first).to eq(404)
    expect(request("GET", "/_fake/nope").first).to eq(404)
    expect(request("GET", "/_fake/health")).to eq([200, { "ok" => true }])
    request("PUT", "/_fake/mode", input: '{"status": 500}')
    expect(request("POST", "/_fake/reset")).to eq([200, { "reset" => true }])
    expect(request("POST", "/ingest", input: "\n").first).to eq(200)
    expect(app.snapshot).to eq("events" => [], "batches" => [{ "idempotency_key" => nil, "ids" => [] }],
                               "refused" => 0)
  end
end

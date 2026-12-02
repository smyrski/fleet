# typed: false
# frozen_string_literal: true

require "json"
require "rack"
require "rack/mock"
require "fleet/chargeback"
require "fleet/testing/fake_finance"
require "support/chargeback_memory_feed"

RSpec.describe Fleet::Testing::FakeFinance::App do
  subject(:app) { described_class.new }

  let(:sink) { Fleet::Chargeback::HttpSink.new(url: "http://finance.test/statements") }

  define_method(:request) do |method, path, input: "", headers: {}|
    status, _headers, chunks = app.call(Rack::MockRequest.env_for(path, method: method, input: input, **headers))
    [status, JSON.parse(chunks.join)]
  end

  define_method(:entry) do |team|
    statement = ChargebackMemoryFeed.statement(team)
    Fleet::Chargeback::Entry.new(id: 1, digest: statement.digest, statement: statement)
  end

  before { stub_request(:post, "http://finance.test/statements").to_rack(app) }

  it "books each statement once by its key, refuses while down, and books a lost reply's statement" do
    sink.deliver(entry("payments"))
    sink.deliver(entry("payments"))
    expect(request("PUT", "/_fake/mode", input: '{"status": 503}')).to eq([200, { "status" => 503 }])
    expect { sink.deliver(entry("search")) }.to raise_error(Fleet::Chargeback::HttpSink::Error, /503/)
    request("PUT", "/_fake/mode", input: '{"status": 200}')
    request("PUT", "/_fake/mode", input: '{"lose_replies": 1}')
    expect { sink.deliver(entry("search")) }.to raise_error(Fleet::Chargeback::HttpSink::Error, /504/)
    sink.deliver(entry("search"))
    state = request("GET", "/_fake/statements")[1]
    expect(state["booked"].map { |b| b["statement"]["team"] }).to eq(%w[payments search])
    expect(state["booked"].first["digest"]).to eq(entry("payments").digest)
    expect(state["deliveries"].map { |d| d["status"] }).to eq([201, 200, 503, 504, 200])
    expect(state["refused"]).to eq(1)
  end

  it "rejects deliveries without a key or with a bad body, unknown routes, and resets" do
    expect(request("POST", "/statements", input: "{}").first).to eq(400)
    expect(request("POST", "/statements", input: "{nope", headers: { "HTTP_IDEMPOTENCY_KEY" => "k" }).first).to eq(400)
    expect(request("POST", "/elsewhere").first).to eq(404)
    expect(request("GET", "/_fake/nope").first).to eq(404)
    request("PUT", "/_fake/mode", input: '{"status": 500}')
    expect(request("POST", "/_fake/reset")).to eq([200, { "reset" => true }])
    sink.deliver(entry("a"))
    expect(request("GET", "/_fake/statements")[1]["deliveries"].size).to eq(1)
  end
end

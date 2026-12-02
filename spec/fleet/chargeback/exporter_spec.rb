# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/chargeback"
require "support/chargeback_memory_feed"

RSpec.describe Fleet::Chargeback::Exporter do
  let(:feed) { ChargebackMemoryFeed.new }
  let(:url) { "https://finance.test/statements" }
  let(:sink) { Fleet::Chargeback::HttpSink.new(url: url) }
  let(:exporter) { described_class.new(feed: feed, sink: sink, name: "erp", batch_size: 2) }

  it "delivers statements in id order, one claim each, up to the batch size" do
    stub_request(:post, url).to_return(status: 201)
    3.times { |i| feed.append("team-#{i}") }
    expect(exporter.tick).to eq(2)
    expect(feed.cursors).to eq("erp" => 2)
    expect(exporter.tick).to eq(1)
    expect(exporter.tick).to eq(0)
    expect(feed.exports).to eq([[1, "erp"], [2, "erp"], [3, "erp"]])
    keys = []
    expect(a_request(:post, url).with { |r| keys << r.headers["Idempotency-Key"] }).to have_been_made.times(3)
    expect(keys).to eq(%w[team-0 team-1 team-2].map { |t| "fleet-chargeback-2026-10-#{t}-v1" })
    expect(exporter.name).to eq("erp")
  end

  it "keeps what it delivered before a refusal and retries the refused statement next time" do
    feed.append("a")
    feed.append("b")
    stub_request(:post, url).to_return({ status: 200 }, { status: 503 }, { status: 200 })
    expect { exporter.tick }.to raise_error(Fleet::Chargeback::HttpSink::Error, /answered 503/)
    expect(feed.cursors).to eq("erp" => 1)
    expect(feed.exports).to eq([[1, "erp"]])
    expect(exporter.tick).to eq(1)
    expect(feed.exports).to eq([[1, "erp"], [2, "erp"]])
  end

  it "answers nil when another exporter holds the destination" do
    feed.append("a")
    feed.hold("erp")
    expect(exporter.tick).to be_nil
  end
end

RSpec.describe Fleet::Chargeback::HttpSink do
  let(:statement) { ChargebackMemoryFeed.statement("payments") }
  let(:entry) { Fleet::Chargeback::Entry.new(id: 7, digest: statement.digest, statement: statement) }

  it "posts the JSON document with the statement's keys and the bearer token" do
    stub_request(:post, "https://finance.test/in").to_return(status: 202)
    described_class.new(url: "https://finance.test/in", token: "t0k").deliver(entry)
    expect(a_request(:post, "https://finance.test/in").with do |r|
      r.headers["Content-Type"] == "application/json" &&
        r.headers["Idempotency-Key"] == "fleet-chargeback-2026-10-payments-v1" &&
        r.headers["X-Fleet-Statement"] == "2026-10/payments" &&
        r.headers["X-Fleet-Statement-Digest"] == statement.digest && r.headers["Authorization"] == "Bearer t0k" &&
        JSON.parse(r.body)["total_usd_micros"] == 42
    end).to have_been_made
  end

  it "posts CSV, counts 409 as delivered, and raises on a refusal or no answer" do
    sink = described_class.new(url: "http://finance.test/in", format: "csv", timeout_ms: 50)
    stub_request(:post, "http://finance.test/in").to_return(status: 409)
    sink.deliver(entry)
    expect(a_request(:post, "http://finance.test/in").with do |r|
      r.headers["Content-Type"] == "text/csv" && !r.headers.key?("Authorization") &&
        r.body.lines.last.include?("payments,,true,a,payments/a")
    end).to have_been_made
    stub_request(:post, "http://finance.test/in").to_return(status: 500)
    expect { sink.deliver(entry) }.to raise_error(described_class::Error, "chargeback destination answered 500")
    stub_request(:post, "http://finance.test/in").to_raise(Errno::ECONNREFUSED)
    expect { sink.deliver(entry) }.to raise_error(described_class::Error, /unreachable: Errno::ECONNREFUSED/)
    expect(sink.url).to eq("http://finance.test/in")
  end
end

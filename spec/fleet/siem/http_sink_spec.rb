# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/siem"

RSpec.describe Fleet::Siem::HttpSink do
  let(:records) { [{ "id" => 4, "kind" => "approval.decided" }, { "id" => 9, "kind" => "credential_issued" }] }

  it "posts NDJSON with the batch's id range and the bearer token" do
    stub_request(:post, "https://siem.test/in").to_return(status: 204)
    described_class.new(url: "https://siem.test/in", token: "t0k").deliver(records)
    expect(a_request(:post, "https://siem.test/in").with do |r|
      r.headers["Content-Type"] == "application/x-ndjson" && r.headers["Idempotency-Key"] == "fleet-audit-4-9" &&
        r.headers["Authorization"] == "Bearer t0k" && r.body.lines.map { |l| JSON.parse(l)["id"] } == [4, 9]
    end).to have_been_made
  end

  it "sends no Authorization without a token and raises on a refusal or no answer" do
    sink = described_class.new(url: "http://siem.test/in", timeout_ms: 50)
    stub_request(:post, "http://siem.test/in").to_return(status: 500)
    expect { sink.deliver(records) }.to raise_error(described_class::Error, "SIEM sink answered 500")
    expect(a_request(:post, "http://siem.test/in").with { |r| !r.headers.key?("Authorization") }).to have_been_made
    stub_request(:post, "http://siem.test/in").to_raise(Errno::ECONNREFUSED)
    expect { sink.deliver(records) }.to raise_error(described_class::Error, /unreachable: Errno::ECONNREFUSED/)
    stub_request(:post, "http://siem.test/in").to_timeout
    expect { sink.deliver(records) }.to raise_error(described_class::Error, /unreachable/)
    expect(sink.url).to eq("http://siem.test/in")
  end
end

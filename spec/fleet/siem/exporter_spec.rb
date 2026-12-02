# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/siem"
require "support/siem_memory_feed"

RSpec.describe Fleet::Siem::Exporter do
  let(:feed) { SiemMemoryFeed.new }
  let(:url) { "http://siem.test/ingest" }
  let(:sink) { Fleet::Siem::HttpSink.new(url: url) }
  let(:now) { [0] }
  let(:exporter) do
    described_class.new(feed: feed, sink: sink, filter: Fleet::Siem::Filter.new, name: "main", batch_size: 3,
                        gap_grace_ms: 1000, clock_ms: -> { now.first })
  end
  let(:received) { [] }

  let(:event) do
    lambda do |kind, detail = { "approved" => true }|
      Fleet::Registry::AuditEvent.new(run_id: "run_1", kind: kind, detail: detail, created_at: "2026-11-08T12:00:00Z")
    end
  end
  # The sink answers `status`; the ids it was sent land in `received`.
  let(:accept_requests) do
    lambda do |status: 200|
      stub_request(:post, url).to_return do |request|
        received.concat(request.body.lines.map { |line| JSON.parse(line)["id"] })
        { status: status }
      end
    end
  end

  it "delivers the kept events in batches and advances past filtered ones" do
    accept_requests.call
    feed.append(event.call("approval.decided"))
    feed.append(event.call("run_started"))
    feed.append(event.call("approval.requested"))
    feed.append(event.call("credential_issued", { "accessor" => "a" }))
    expect(exporter.tick).to eq(2)
    expect(feed.cursors["main"]).to eq(3)
    expect(exporter.tick).to eq(1)
    expect(exporter.tick).to eq(0)
    expect(received).to eq([1, 3, 4])
    expect(feed.cursors["main"]).to eq(4)
  end

  it "advances without a request when a batch has nothing for the SIEM" do
    feed.append(event.call("run_started"))
    expect(exporter.tick).to eq(0)
    expect(feed.cursors["main"]).to eq(1)
    expect(a_request(:post, url)).not_to have_been_made
  end

  it "keeps the cursor when the sink is down and delivers the same batch, once, when it is back" do
    accept_requests.call(status: 503)
    feed.append(event.call("approval.decided"))
    expect { exporter.tick }.to raise_error(Fleet::Siem::HttpSink::Error, "SIEM sink answered 503")
    expect(feed.cursors["main"]).to be_nil
    received.clear
    accept_requests.call
    expect(exporter.tick).to eq(1)
    expect(exporter.tick).to eq(0)
    expect(received).to eq([1])
  end

  it "waits at a gap until it has been open for the grace period, then skips it" do
    accept_requests.call
    feed.append(event.call("approval.decided"), id: 1)
    feed.append(event.call("approval.decided"), id: 3)
    feed.append(event.call("approval.decided"), id: 6)
    expect(exporter.tick).to eq(1)
    expect(feed.cursors["main"]).to eq(1)
    now[0] = 999
    expect(exporter.tick).to eq(0)
    feed.append(event.call("approval.decided"), id: 2) # the open transaction commits
    expect(exporter.tick).to eq(2)
    expect(feed.cursors["main"]).to eq(3)
    expect(exporter.tick).to eq(0) # the 4..5 gap, first seen with the batch at 0, is still young
    now[0] = 1000
    expect(exporter.tick).to eq(1)
    expect(received).to eq([1, 2, 3, 6])
  end

  it "skips every gap of a batch together once the grace has passed" do
    accept_requests.call
    [2, 4, 6].each { |id| feed.append(event.call("approval.decided"), id: id) }
    expect(exporter.tick).to eq(0)
    now[0] = 1000
    expect(exporter.tick).to eq(3)
    expect(feed.cursors["main"]).to eq(6)
  end

  it "starts a new destination after the newest event when told to start from the latest" do
    accept_requests.call
    2.times { feed.append(event.call("approval.decided")) }
    latest = described_class.new(feed: feed, sink: sink, filter: Fleet::Siem::Filter.new, name: "fresh",
                                 from_latest: true, clock_ms: -> { 0 })
    expect(latest.tick).to eq(0)
    expect(feed.cursors["fresh"]).to eq(2)
    feed.append(event.call("approval.requested"))
    expect(latest.tick).to eq(1)
    expect(received).to eq([3])
  end

  it "does nothing while another exporter holds the claim" do
    feed.append(event.call("approval.decided"))
    feed.hold("main")
    expect(exporter.tick).to be_nil
    expect(exporter.name).to eq("main")
  end
end

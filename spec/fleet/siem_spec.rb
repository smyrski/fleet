# typed: false
# frozen_string_literal: true

require "spec_helper"
require "logger"
require "stringio"
require "fleet/siem"
require "support/siem_memory_feed"

RSpec.describe Fleet::Siem do
  let(:log) { StringIO.new }
  let(:logger) { Logger.new(log) }

  describe ".config_from_env" do
    it "is off without a URL and reads every setting" do
      expect(described_class.config_from_env({ "FLEET_SIEM_URL" => " " })).to be_nil
      config = described_class.config_from_env(
        { "FLEET_SIEM_URL" => "http://siem/in", "FLEET_SIEM_TOKEN" => "t", "FLEET_SIEM_NAME" => "splunk",
          "FLEET_SIEM_CATEGORIES" => "approval, run", "FLEET_SIEM_KINDS" => "memory_*", "FLEET_SIEM_REDACT" => "",
          "FLEET_SIEM_HASH" => "accessor,request_id", "FLEET_SIEM_INTERVAL_MS" => "250", "FLEET_SIEM_BATCH" => "10",
          "FLEET_SIEM_GAP_GRACE_MS" => "500", "FLEET_SIEM_START" => "earliest" }
      )
      expect([config.url, config.token, config.name, config.interval_ms, config.max_backoff_ms, config.batch_size,
              config.gap_grace_ms]).to eq(["http://siem/in", "t", "splunk", 250, 60_000, 10, 500])
      expect(config.from_latest).to be(false)
      expect(config.filter.instance_variable_get(:@categories)).to eq(%w[approval run])
      expect(config.filter.instance_variable_get(:@redact)).to eq([])
      defaults = described_class.config_from_env({ "FLEET_SIEM_URL" => "http://siem/in" })
      expect([defaults.name, defaults.interval_ms, defaults.batch_size, defaults.gap_grace_ms, defaults.token])
        .to eq(["default", 2000, 200, 10_000, nil])
      expect(defaults.from_latest).to be(true) # a first deploy does not replay the whole history
      expect(described_class.config_from_env({ "FLEET_SIEM_URL" => "x", "FLEET_SIEM_START" => " latest " }).from_latest)
        .to be(true)
      expect { described_class.config_from_env({ "FLEET_SIEM_URL" => "x", "FLEET_SIEM_START" => "now" }) }
        .to raise_error(ArgumentError, 'FLEET_SIEM_START must be latest or earliest, not "now"')
      expect { described_class.config_from_env({ "FLEET_SIEM_URL" => "x", "FLEET_SIEM_BATCH" => "many" }) }
        .to raise_error(ArgumentError)
    end
  end

  describe ".start" do
    it "stays off without a URL or without the Postgres feed" do
      expect(described_class.start(env: {}, feed: SiemMemoryFeed.new, logger: logger)).to be_nil
      expect(described_class.start(env: { "FLEET_SIEM_URL" => "http://siem/in" }, feed: nil, logger: logger)).to be_nil
      expect(log.string).to include("SIEM export is off")
    end

    it "exports on a thread until stopped" do
      stub_request(:post, "https://siem.test/in").to_return(status: 200)
      feed = SiemMemoryFeed.new
      feed.append(Fleet::Registry::AuditEvent.new(kind: "approval.requested", created_at: "2026-11-08T12:00:00Z"))
      runner = described_class.start(env: { "FLEET_SIEM_URL" => "https://user:pw@siem.test/in",
                                            "FLEET_SIEM_INTERVAL_MS" => "10" }, feed: feed, logger: logger)
      expect(runner.start).to be(runner)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) + 5000
      sleep 0.01 until feed.cursors["default"] == 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC,
                                                                             :millisecond) > deadline
      runner.stop
      expect(feed.cursors["default"]).to eq(1)
      expect(log.string).to include("SIEM export default to siem.test")
      expect(log.string).not_to include("pw")
    end
  end

  describe Fleet::Siem::Runner do
    let(:exporter) { instance_double(Fleet::Siem::Exporter, name: "main") }
    let(:runner) { described_class.new(exporter, interval_ms: 100, max_backoff_ms: 1000, logger: logger) }

    it "goes straight on after a delivery, pauses when idle, and backs off on failures" do
      allow(exporter).to receive(:tick).and_return(3, 0, nil)
      expect(runner.pass(0)).to eq([0, 0])
      expect(runner.pass(0)).to eq([0, 100])
      expect(runner.pass(0)).to eq([0, 100])
      allow(exporter).to receive(:tick).and_raise(Fleet::Siem::HttpSink::Error, "SIEM sink answered 503")
      expect(runner.pass(0)).to eq([1, 100])
      expect(runner.pass(1)).to eq([2, 200])
      expect(runner.pass(4)).to eq([5, 1000])
      expect(runner.pass(40)).to eq([41, 1000])
      expect(log.string).to include("SIEM export main failed (attempt 2): Fleet::Siem::HttpSink::Error: " \
                                    "SIEM sink answered 503")
    end

    it "stops cleanly when it never started" do
      expect { runner.stop }.not_to raise_error
    end

    it "goes straight on after a delivery and stops between passes" do
      ticks = 0
      allow(exporter).to receive(:tick) do
        ticks += 1
        runner.instance_variable_get(:@stop) << :stop if ticks == 2
        1
      end
      runner.start
      runner.instance_variable_get(:@thread).join
      runner.stop
      expect(ticks).to eq(2)
    end
  end
end

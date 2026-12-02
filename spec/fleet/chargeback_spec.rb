# typed: false
# frozen_string_literal: true

require "spec_helper"
require "logger"
require "stringio"
require "fleet/chargeback"
require "support/chargeback_memory_feed"

RSpec.describe Fleet::Chargeback do
  let(:log) { StringIO.new }
  let(:logger) { Logger.new(log) }

  describe ".config_from_env" do
    it "is off without a URL and reads every setting" do
      expect(described_class.config_from_env({ "FLEET_CHARGEBACK_URL" => " " })).to be_nil
      config = described_class.config_from_env(
        { "FLEET_CHARGEBACK_URL" => "http://erp/in", "FLEET_CHARGEBACK_TOKEN" => "t", "FLEET_CHARGEBACK_NAME" => "erp",
          "FLEET_CHARGEBACK_FORMAT" => " csv ", "FLEET_CHARGEBACK_INTERVAL_MS" => "250",
          "FLEET_CHARGEBACK_BATCH" => "3" }
      )
      expect(config.serialize).to eq("url" => "http://erp/in", "token" => "t", "name" => "erp", "format" => "csv",
                                     "interval_ms" => 250, "max_backoff_ms" => 300_000, "batch_size" => 3)
      defaults = described_class.config_from_env({ "FLEET_CHARGEBACK_URL" => "http://erp/in" })
      expect([defaults.name, defaults.format, defaults.interval_ms, defaults.batch_size, defaults.token])
        .to eq(["default", "json", 30_000, 10, nil])
      expect { described_class.config_from_env({ "FLEET_CHARGEBACK_URL" => "x", "FLEET_CHARGEBACK_FORMAT" => "xml" }) }
        .to raise_error(ArgumentError, 'FLEET_CHARGEBACK_FORMAT must be json or csv, not "xml"')
      expect { described_class.config_from_env({ "FLEET_CHARGEBACK_URL" => "x", "FLEET_CHARGEBACK_BATCH" => "lots" }) }
        .to raise_error(ArgumentError)
    end
  end

  describe ".start" do
    it "stays off without a URL or without the Postgres feed" do
      expect(described_class.start(env: {}, feed: ChargebackMemoryFeed.new, logger: logger)).to be_nil
      expect(described_class.start(env: { "FLEET_CHARGEBACK_URL" => "http://erp/in" }, feed: nil, logger: logger))
        .to be_nil
      expect(log.string).to include("chargeback push is off")
    end

    it "pushes on a thread until stopped and logs failures under its own label" do
      stub_request(:post, "https://erp.test/in").to_return({ status: 500 }, { status: 200 })
      feed = ChargebackMemoryFeed.new
      feed.append("payments")
      runner = described_class.start(env: { "FLEET_CHARGEBACK_URL" => "https://user:pw@erp.test/in",
                                            "FLEET_CHARGEBACK_INTERVAL_MS" => "10" }, feed: feed, logger: logger)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) + 5000
      sleep 0.01 until feed.cursors["default"] == 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC,
                                                                             :millisecond) > deadline
      runner.stop
      expect(feed.cursors["default"]).to eq(1)
      expect(log.string).to include("chargeback push default to erp.test as json")
      expect(log.string).to include("chargeback push default failed (attempt 1)")
      expect(log.string).not_to include("pw")
    end
  end
end

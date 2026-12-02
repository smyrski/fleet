# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/chargeback"

RSpec.describe Fleet::Chargeback::Period do
  it "parses a month and gives its UTC bounds in the ledger's format" do
    period = described_class.parse(" 2026-10 ")
    expect([period.to_s, period.starts_at, period.ends_at]).to eq(%w[2026-10 2026-10-01T00:00:00Z 2026-11-01T00:00:00Z])
    expect([period.window.from, period.window.to]).to eq(%w[2026-10-01T00:00:00Z 2026-11-01T00:00:00Z])
    expect(described_class.of("2026-03-31T23:59:59Z").to_s).to eq("2026-03")
  end

  it "steps across year ends" do
    expect(described_class.parse("2026-12").next.to_s).to eq("2027-01")
    expect(described_class.parse("2026-12").ends_at).to eq("2027-01-01T00:00:00Z")
    expect(described_class.parse("2027-01").previous.to_s).to eq("2026-12")
    expect(described_class.parse("2026-05").previous.to_s).to eq("2026-04")
  end

  it "knows when it has ended" do
    period = described_class.parse("2026-10")
    expect(period.ended?("2026-10-31T23:59:59Z")).to be(false)
    expect(period.ended?("2026-11-01T00:00:00Z")).to be(true)
  end

  it "refuses anything but YYYY-MM" do
    %w[2026-13 2026-1 26-10 2026/10].each do |text|
      expect { described_class.parse(text) }.to raise_error(Fleet::Chargeback::InvalidWindow, /is not a period/)
    end
  end
end

RSpec.describe Fleet::Chargeback::Window do
  it "takes dates as UTC day starts and ISO8601 times in any offset" do
    window = described_class.parse("2026-10-01", "2026-10-15T02:00:00+02:00")
    expect([window.from, window.to]).to eq(%w[2026-10-01T00:00:00Z 2026-10-15T00:00:00Z])
  end

  it "refuses an empty range and text that is no time" do
    expect { described_class.parse("2026-10-02", "2026-10-02") }
      .to raise_error(Fleet::Chargeback::InvalidWindow, /the range is empty/)
    expect { described_class.parse("yesterday", "2026-10-02") }
      .to raise_error(Fleet::Chargeback::InvalidWindow, /"yesterday" is not a date/)
  end
end

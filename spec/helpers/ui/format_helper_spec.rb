# typed: false
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Ui::FormatHelper, type: :helper do
  it "renders micro-USD rounded half up to four decimals with integer math" do
    expect(helper.usd(0)).to eq("$0.0000")
    expect(helper.usd(49)).to eq("$0.0000")
    expect(helper.usd(50)).to eq("$0.0001")
    expect(helper.usd(12_345)).to eq("$0.0123")
    expect(helper.usd(1_234_567_890)).to eq("$1234.5679")
  end

  it "renders the cache hit share of a call's prompt in whole percent, rounded down" do
    usage = ->(**t) { Fleet::Contracts::Usage.new(**t) }
    expect(helper.cache_hit(usage.call(input_tokens: 100, cached_tokens: 1_800, cache_creation_tokens: 100)))
      .to eq("90%")
    expect(helper.cache_hit(usage.call(input_tokens: 2, cached_tokens: 1))).to eq("33%")
    expect(helper.cache_hit(usage.call(input_tokens: 500, cache_creation_tokens: 3_000))).to eq("0%")
    expect(helper.cache_hit(usage.call)).to eq("—")
  end

  it "renders unparseable times and durations as dashes and short durations in seconds" do
    expect(helper.at(nil)).to eq("—")
    expect(helper.duration("not a time", nil)).to eq("—")
    expect(helper.duration("2026-10-31T00:00:00Z", "2026-10-31T00:00:42Z")).to eq("42s")
  end

  it "renders expiry as unknown, expired, seconds, or minutes left" do
    expect(helper.time_left("garbage")).to eq("unknown expiry")
    expect(helper.time_left("2020-01-01T00:00:00Z")).to eq("expired")
    expect(helper.time_left((Time.current + 30).iso8601)).to match(/\A\d+s left\z/)
    expect(helper.time_left((Time.current + 600).iso8601)).to match(/\A\d+m \d+s left\z/)
  end
end

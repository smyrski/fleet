# typed: false
# frozen_string_literal: true

require "fleet/gateway/rate_limiter"
require "fleet/registry"

RSpec.describe Fleet::Gateway::RateLimiter do
  let(:now) { [0] } # integer milliseconds
  let(:limiter) { described_class.new(per_minute: 2, clock: -> { now[0] }) }

  it "allows up to the capacity, then refuses, then refills over time in whole tokens" do
    expect(limiter.allow?("api")).to be(true)
    expect(limiter.allow?("api")).to be(true)
    expect(limiter.allow?("api")).to be(false)
    now[0] = 15_000 # half a token: carried as a remainder, nothing to take yet
    expect(limiter.allow?("api")).to be(false)
    now[0] = 30_000 # 2/min => one token per 30 000 ms
    expect(limiter.allow?("api")).to be(true)
    expect(limiter.allow?("api")).to be(false)
  end

  it "keeps separate buckets per key and caps refill at capacity" do
    expect(limiter.allow?("a")).to be(true)
    expect(limiter.allow?("a")).to be(true)
    expect(limiter.allow?("b")).to be(true)
    now[0] = 1_000_000
    expect(limiter.allow?("a")).to be(true)
    expect(limiter.allow?("a")).to be(true)
    expect(limiter.allow?("a")).to be(false)
  end

  it "uses an integer monotonic millisecond clock by default" do
    expect(described_class.new(per_minute: 60).allow?("x")).to be(true)
    expect(described_class::MONOTONIC.call).to be_a(Integer)
  end
end

RSpec.describe Fleet::Gateway::RegistryRateLimiter do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:now) { [1_700_000_000_000] }
  let(:limiter) { described_class.new(store: store, per_minute: 1, clock: -> { now[0] }) }

  it "takes tokens from the registry bucket so every replica shares one count" do
    expect(limiter.allow?("api")).to be(true)
    expect(limiter.allow?("api")).to be(false)
    expect(described_class.new(store: store, per_minute: 1, clock: -> { now[0] }).allow?("api")).to be(false)
    now[0] += 60_000
    expect(limiter.allow?("api")).to be(true)
  end

  it "uses the epoch millisecond clock by default" do
    expect(described_class.new(store: store, per_minute: 5).allow?("x")).to be(true)
    expect(described_class::EPOCH_MS.call).to be_a(Integer)
  end
end

# typed: false
# frozen_string_literal: true

require "fleet/brain"

RSpec.describe Fleet::Brain::Pricing do
  let(:usage) do
    Fleet::Contracts::Usage.new(input_tokens: 1_000, output_tokens: 500, cached_tokens: 10_000,
                                cache_creation_tokens: 2_000)
  end
  let(:table) { Fleet::ModelConfig.default(env: {}).prices }

  define_method(:info) do |input: 2.0, output: 10.0, cache_read: 0.2, cache_write: 2.5|
    instance_double(RubyLLM::Model::Info, input_price_per_million: input, output_price_per_million: output,
                                          cache_read_input_price_per_million: cache_read,
                                          cache_write_input_price_per_million: cache_write)
  end

  describe ".rates_for" do
    it "uses registry prices, converted exactly to integer micro-USD, when the table has no entry" do
      rates = described_class.rates_for(provider: "openai", model: "gpt-5", table: table,
                                        info: info(input: 1.25, output: 10, cache_read: 0.125, cache_write: 0.1))
      expect(rates.serialize).to eq({ "input" => 1_250_000, "output" => 10_000_000, "cached_input" => 125_000,
                                      "cache_creation" => 100_000 })
    end

    it "derives the cache-read rate from input, and prices cache writes as input, when the registry lacks them" do
      rates = described_class.rates_for(provider: "openai", model: "x", table: {},
                                        info: info(cache_read: nil, cache_write: nil))
      expect(rates.cached_input).to eq(200_000)
      expect(rates.cache_creation).to eq(2_000_000)
    end

    it "prefers the platform table over the registry, for negotiated and self-hosted rates" do
      rates = described_class.rates_for(provider: "anthropic", model: "claude-sonnet-5-5", table: table,
                                        info: info(input: 99.0))
      expect(rates.input).to eq(2_000_000)
      expect(described_class.rates_for(provider: "triton", model: "llama-3-3-70b-instruct", table: table).output)
        .to eq(300_000)
    end

    it "is nil for models priced nowhere" do
      expect(described_class.rates_for(provider: "openai", model: "unknown", table: table)).to be_nil
      expect(described_class.rates_for(provider: "openai", model: "unknown", table: table, info: info(output: nil)))
        .to be_nil
    end
  end

  describe ".cost_micros" do
    let(:rates) do
      Fleet::ModelConfig::Rates.new(input: 2_000_000, output: 10_000_000, cached_input: 200_000,
                                    cache_creation: 2_500_000)
    end

    it "prices each token class at its own rate in integer micro-USD" do
      # 1000*2 + 10000*0.2 + 2000*2.5 + 500*10 = 2000 + 2000 + 5000 + 5000 = 14000 micro-USD
      expect(described_class.cost_micros(usage: usage, rates: rates)).to be_an(Integer).and eq(14_000)
    end

    it "rounds half up once over the whole call" do
      one = Fleet::Contracts::Usage.new(input_tokens: 1, output_tokens: 0, cached_tokens: 0, cache_creation_tokens: 0)
      half = Fleet::ModelConfig::Rates.derive(input: 500_000, output: 0)
      below = Fleet::ModelConfig::Rates.derive(input: 499_999, output: 0)
      expect(described_class.cost_micros(usage: one, rates: half)).to eq(1)
      expect(described_class.cost_micros(usage: one, rates: below)).to eq(0)
    end

    it "is zero when the model is unpriced, self-hosted or not" do
      expect(described_class.cost_micros(usage: usage, rates: nil)).to eq(0)
    end
  end
end

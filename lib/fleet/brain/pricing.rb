# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/model_config"

module Fleet
  module Brain
    # Prices one model call (design §13). Rates come from the platform price table first
    # (negotiated rates, self-hosted GPU amortization), then the RubyLLM registry. Cached
    # input is priced at the cached rate and cache writes at the cache-creation rate, so the
    # saving from prompt caching is visible per run. All arithmetic is in integer micro-USD,
    # and the cost contract, the ledger and run spend carry that Integer unchanged; an
    # unpriced model, hosted or self-hosted, costs zero.
    module Pricing
      extend T::Sig

      Rates = ModelConfig::Rates

      MICROS_PER_USD = Money::MICROS_PER_USD
      TOKENS_PER_RATE = 1_000_000

      sig do
        params(provider: String, model: String, table: T::Hash[String, Rates], info: T.untyped)
          .returns(T.nilable(Rates))
      end
      def self.rates_for(provider:, model:, table:, info: nil)
        table["#{provider}/#{model}"] || from_info(info)
      end

      # Registry prices are decimal USD per million tokens; they are converted exactly
      # (through their decimal string) to integer micro-USD. A registry model without a
      # cache-write price (OpenAI, Gemini, Amazon Nova, which charge no write premium)
      # prices cache writes as ordinary input; one without a cache-read price gets the
      # derived tenth of input.
      sig { params(info: T.untyped).returns(T.nilable(Rates)) }
      def self.from_info(info)
        return nil if info.nil?

        input = info.input_price_per_million
        output = info.output_price_per_million
        return nil if input.nil? || output.nil?

        input_micros = micros(input)
        Rates.derive(input: input_micros, output: micros(output),
                     cached_input: info.cache_read_input_price_per_million&.then { |v| micros(v) },
                     cache_creation: info.cache_write_input_price_per_million&.then { |v| micros(v) } || input_micros)
      end

      sig { params(usd: Numeric).returns(Integer) }
      def self.micros(usd)
        (usd.to_s.to_r * MICROS_PER_USD).round
      end

      # Micro-USD for the call, rounded half up once over the whole sum.
      sig { params(usage: Contracts::Usage, rates: T.nilable(Rates)).returns(Integer) }
      def self.cost_micros(usage:, rates:)
        return 0 if rates.nil?

        total = (usage.input_tokens * rates.input) + (usage.cached_tokens * rates.cached_input) +
                (usage.cache_creation_tokens * rates.cache_creation) + (usage.output_tokens * rates.output)
        (total + (TOKENS_PER_RATE / 2)) / TOKENS_PER_RATE
      end
    end
  end
end

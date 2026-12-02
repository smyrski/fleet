# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Gateway
    # Per-trigger admission limits from agent.yaml (design §5.3 `concurrency`), looked up on
    # the active agent version so a caller cannot raise its own limit. Applies to every
    # trigger source; the result only ever narrows the gateway-wide FLEET_MAX_PARALLEL.
    module TriggerLimits
      extend T::Sig

      # The `concurrency.max_parallel` that applies to an event from `source`: that of
      # trigger `index` when it is a `source` trigger, otherwise the smallest one set by any
      # `source` trigger (the gateway does not evaluate `match`, so it cannot tell which one
      # fired, and the strictest is the safe choice). Nil when none sets one, so the
      # gateway-wide limit applies. Malformed entries are ignored.
      sig do
        params(triggers: T::Array[T::Hash[String, T.untyped]], source: String, index: T.untyped)
          .returns(T.nilable(Integer))
      end
      def self.max_parallel(triggers, source:, index: nil)
        mine = triggers.select { |t| t.is_a?(Hash) && t["type"] == source }
        chosen = index.is_a?(Integer) && index >= 0 ? triggers[index] : nil
        mine = [chosen] if chosen && mine.include?(chosen)
        mine.filter_map { |t| limit(t) }.min
      end

      sig { params(trigger: T::Hash[String, T.untyped]).returns(T.nilable(Integer)) }
      def self.limit(trigger)
        value = trigger.dig("concurrency", "max_parallel")
        value.is_a?(Integer) && value.positive? ? value : nil
      end
    end
  end
end

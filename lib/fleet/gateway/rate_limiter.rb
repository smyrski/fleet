# typed: strict
# frozen_string_literal: true

require "fleet/registry/token_bucket"

module Fleet
  module Gateway
    # In-memory token bucket per key (a trigger source), in integer arithmetic: capacity
    # and tokens are integers, time is monotonic integer milliseconds, refill is whole
    # tokens with the remainder carried (see Registry::TokenBucket). Process-local, so it
    # is the local/dev fallback only: with a database configured the gateway uses
    # `RegistryRateLimiter`, which every replica shares (design §8.8a).
    class RateLimiter
      extend T::Sig

      Clock = T.type_alias { T.proc.returns(Integer) }
      MONOTONIC = T.let(-> { T.cast(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond), Integer) }, Clock)

      Bucket = T.type_alias { [Integer, Integer, Integer] } # tokens, remainder, last refill ms

      sig { params(per_minute: Integer, clock: Clock).void }
      def initialize(per_minute:, clock: MONOTONIC)
        @per_minute = per_minute
        @clock = clock
        @mutex = T.let(Mutex.new, Mutex)
        @buckets = T.let({}, T::Hash[String, Bucket])
      end

      # Takes one token for `key`; false when the bucket is empty.
      sig { params(key: String).returns(T::Boolean) }
      def allow?(key)
        @mutex.synchronize do
          now = @clock.call
          tokens, remainder, last = @buckets.fetch(key) { [@per_minute, 0, now] }
          allowed, tokens, remainder = Registry::TokenBucket.take(tokens: tokens, remainder: remainder,
                                                                  elapsed_ms: now - last, per_minute: @per_minute)
          @buckets[key] = [tokens, remainder, now]
          allowed
        end
      end
    end

    # The shared limiter: one bucket row per key in the registry, taken under a row lock,
    # timed by the epoch millisecond clock so replicas agree on elapsed time.
    class RegistryRateLimiter
      extend T::Sig

      Clock = T.type_alias { T.proc.returns(Integer) }
      EPOCH_MS = T.let(-> { T.cast(Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond), Integer) }, Clock)

      sig { params(store: Registry::Store, per_minute: Integer, clock: Clock).void }
      def initialize(store:, per_minute:, clock: EPOCH_MS)
        @store = store
        @per_minute = per_minute
        @clock = clock
      end

      sig { params(key: String).returns(T::Boolean) }
      def allow?(key)
        @store.take_rate_token(key, per_minute: @per_minute, now_ms: @clock.call)
      end
    end

    # Either limiter; both answer `allow?(key)`.
    Limiter = T.type_alias { T.any(RateLimiter, RegistryRateLimiter) }
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Registry
    # Integer token-bucket arithmetic shared by the registry-backed rate limiter and the
    # in-process fallback. A bucket holds `per_minute` tokens of capacity and refills at
    # `per_minute` tokens per minute. Time is integer milliseconds; refill is
    # `elapsed_ms * per_minute / 60_000` whole tokens and the division remainder (in
    # token-milliseconds) is carried forward, so no Float appears anywhere.
    module TokenBucket
      extend T::Sig

      MS_PER_MINUTE = 60_000

      # Bucket state: [tokens, remainder] as integers.
      State = T.type_alias { [Integer, Integer] }

      # Refills the bucket for `elapsed_ms` and takes one token when one is available.
      # Returns [allowed, tokens, remainder]. A negative elapsed time (clock skew between
      # replicas) refills nothing; a full bucket drops the remainder so it cannot bank
      # more than the capacity.
      sig do
        params(tokens: Integer, remainder: Integer, elapsed_ms: Integer, per_minute: Integer)
          .returns([T::Boolean, Integer, Integer])
      end
      def self.take(tokens:, remainder:, elapsed_ms:, per_minute:)
        tokens, remainder = refill(tokens: tokens, remainder: remainder, elapsed_ms: elapsed_ms,
                                   per_minute: per_minute)
        allowed = tokens >= 1
        tokens -= 1 if allowed
        [allowed, tokens, remainder]
      end

      sig do
        params(tokens: Integer, remainder: Integer, elapsed_ms: Integer, per_minute: Integer).returns(State)
      end
      def self.refill(tokens:, remainder:, elapsed_ms:, per_minute:)
        units = ([elapsed_ms, 0].max * per_minute) + remainder
        whole, remainder = units.divmod(MS_PER_MINUTE)
        tokens += whole
        return [per_minute, 0] if tokens >= per_minute

        [tokens, remainder]
      end
    end
  end
end

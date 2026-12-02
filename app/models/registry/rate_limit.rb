# typed: strict
# frozen_string_literal: true

module Registry
  # Per-source token bucket (design §7.3 step 6): integer tokens, carried remainder, and
  # the last refill time in epoch milliseconds.
  class RateLimit < Row
    self.table_name = "rate_limits"
    self.primary_key = "key"
  end
end

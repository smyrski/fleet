# typed: strict
# frozen_string_literal: true

module Registry
  # Lock rows for per-key admission decisions (design §8.8a): the ledger takes
  # `SELECT ... FOR UPDATE` on the key's row; the value itself is unused today.
  class Counter < Row
    self.table_name = "counters"
    self.primary_key = "key"
  end
end

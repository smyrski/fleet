# typed: strict
# frozen_string_literal: true

module Registry
  # Cost ledger row (design §13); natural key run_id, turn, model. `usage` is JSON.
  class Cost < Row
    self.table_name = "costs"
  end
end

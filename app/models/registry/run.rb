# typed: strict
# frozen_string_literal: true

module Registry
  # One agent run (design §8); `lineage` and `outcome` are JSON, the rest is queryable.
  class Run < Row
    self.table_name = "runs"
    self.primary_key = "run_id"
  end
end

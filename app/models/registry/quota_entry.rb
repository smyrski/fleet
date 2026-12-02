# typed: strict
# frozen_string_literal: true

module Registry
  # One quota ledger row per run (design §13): a reservation, then the settled spend.
  class QuotaEntry < Row
    self.table_name = "quota_entries"
    self.primary_key = "run_id"
  end
end

# typed: strict
# frozen_string_literal: true

module Registry
  # One closed chargeback month (design §13 "Chargeback"); natural key `period` (YYYY-MM).
  class ChargebackPeriod < Row
    self.table_name = "chargeback_periods"
    self.primary_key = "period"
  end
end

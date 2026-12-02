# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Chargeback
    # Raised when a month may not be closed (yet): it has not ended, or an earlier month
    # still holds unbilled ledger rows and must be closed first.
    class CloseRefused < StandardError; end

    # A closed month as `chargeback_periods` records it.
    class ClosedPeriod < T::Struct
      extend T::Sig

      const :period, String
      const :closed_at, String
      const :closed_by, String
      const :statements, Integer
      const :rows, Integer
      const :total_usd_micros, Integer
      const :adjustments_usd_micros, Integer

      sig { params(row: T::Hash[String, T.untyped]).returns(ClosedPeriod) }
      def self.from_row(row)
        new(period: row.fetch("period"), closed_at: row.fetch("closed_at"), closed_by: row.fetch("closed_by"),
            statements: Integer(row.fetch("statements")), rows: Integer(row.fetch("rows")),
            total_usd_micros: Integer(row.fetch("total_usd_micros")),
            adjustments_usd_micros: Integer(row.fetch("adjustments_usd_micros")))
      end

      sig { returns(T::Hash[String, T.untyped]) }
      def to_h = T.unsafe(self).serialize
    end
  end
end

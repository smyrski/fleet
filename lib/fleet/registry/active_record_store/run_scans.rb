# typed: strict
# frozen_string_literal: true

require "fleet/registry/ledger"
require "fleet/registry/active_record_store/rows"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # The reaper's paged scans (design §8.7), each a bounded keyset query: a row-value
      # comparison on (time, run_id) continues where the last page ended, served by the
      # partial index on active runs' (started_at, run_id) and the index on
      # (finished_at, run_id).
      module RunScans
        extend T::Sig

        sig { params(after: T.nilable(RunKey), limit: Integer).returns(T::Array[RunRecord]) }
        def self.active(after:, limit:)
          scope = ::Registry::Run.where(status: Registry::Ledger::ACTIVE_STATUSES)
          page(scope, :started_at, after, limit)
        end

        sig { params(after: T.nilable(RunKey), through: String, limit: Integer).returns(T::Array[RunRecord]) }
        def self.finished(after:, through:, limit:)
          scope = ::Registry::Run.where.not(status: Registry::Ledger::ACTIVE_STATUSES).where(finished_at: ..through)
          page(scope, :finished_at, after, limit)
        end

        sig do
          params(scope: T.untyped, column: Symbol, after: T.nilable(RunKey), limit: Integer)
            .returns(T::Array[RunRecord])
        end
        def self.page(scope, column, after, limit)
          scope = scope.where("(#{column}, run_id) > (?, ?)", *after) if after
          scope.order(column, :run_id).limit(limit).map { |row| Rows.run(row.attributes) }
        end
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/registry/records"
require "fleet/registry/ledger"

module Fleet
  module Registry
    # The reaper's paged scans over the MemoryStore's runs, ordered and bounded as the
    # ActiveRecord store's queries are. The caller holds the store's mutex.
    module MemoryScan
      extend T::Sig

      sig { params(runs: T::Array[RunRecord], after: T.nilable(RunKey), limit: Integer).returns(T::Array[RunRecord]) }
      def self.active(runs, after, limit)
        page(runs, after, limit) { |r| Ledger::ACTIVE_STATUSES.include?(r.status) ? r.started_at : nil }
      end

      sig do
        params(runs: T::Array[RunRecord], after: T.nilable(RunKey), through: String, limit: Integer)
          .returns(T::Array[RunRecord])
      end
      def self.finished(runs, after, through, limit)
        page(runs, after, limit) do |r|
          finished = r.finished_at
          finished if finished && finished <= through && !Ledger::ACTIVE_STATUSES.include?(r.status)
        end
      end

      # Runs `key` gives a sort time for (nil leaves a run out), ordered by (time, run_id),
      # strictly after `after`, at most `limit`.
      sig do
        params(runs: T::Array[RunRecord], after: T.nilable(RunKey), limit: Integer,
               key: T.proc.params(run: RunRecord).returns(T.nilable(String))).returns(T::Array[RunRecord])
      end
      def self.page(runs, after, limit, &key)
        keyed = runs.filter_map do |run|
          time = key.call(run)
          [[time, run.run_id], run] if time
        end
        keyed = keyed.select { |(k, _)| (k <=> after).to_i.positive? } if after
        keyed.sort_by(&:first).first(limit).map(&:last)
      end
    end
  end
end

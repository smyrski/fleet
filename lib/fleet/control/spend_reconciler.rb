# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "sorbet-runtime"
require "fleet/registry"

module Fleet
  module Control
    # Keeps closed runs' spend equal to the cost ledger (design §8.7, §12). A run row's
    # spend is written by its workflow from its own counters; when `subagent.collect` could
    # not read a child the parent counts the child's reservation instead, and a child the
    # reaper closes after its parent finished adds to every ancestor's subtree. The ledger
    # (`spend_for_run`, the run and its descendants) is the truth: a row that differs is
    # rewritten, its quota reservation (only a root holds one) re-settled to it, and a
    # `reaper.spend_reconciled` audit records both figures, in integer micro-USD.
    #
    # Each tick checks at most `batch` runs that finished at least `delay_ms` ago, after a
    # cursor kept in the registry (`cursors`, advanced by compare-and-set, so two reapers
    # never both move it), starting a day back the first time. Runs closed by the reaper
    # have their ancestors checked at once (`ancestors`).
    class SpendReconciler
      extend T::Sig

      CURSOR = "reaper:finished_runs"
      BATCH = 200
      FIRST_LOOKBACK_MS = 86_400_000
      MAX_DEPTH = 16 # a lineage deeper than any max_depth; stops a malformed cycle

      sig { params(store: Registry::Store, clock: T.proc.returns(Time), delay_ms: Integer, batch: Integer).void }
      def initialize(store:, clock:, delay_ms:, batch: BATCH)
        @store = store
        @clock = clock
        @delay_ms = delay_ms
        @batch = batch
      end

      # One page of recently finished runs; returns the ids whose spend it corrected.
      sig { params(errors: T::Hash[String, String]).returns(T::Array[String]) }
      def sweep(errors:)
        through = iso(epoch_ms - @delay_ms)
        cursor = @store.get_cursor(CURSOR)
        after = cursor ? parse(cursor.value) : [iso(epoch_ms - @delay_ms - FIRST_LOOKBACK_MS), ""]
        runs = @store.finished_runs(after: after, through: through, limit: @batch)
        fixed = runs.select { |run| safely(run.run_id, errors) { reconcile(run) } }
        last = runs.last
        advance(cursor, [last.finished_at.to_s, last.run_id]) if last
        fixed.map(&:run_id)
      end

      # The closed ancestors of `run`, nearest first, reconciled; returns the ids it corrected.
      sig { params(run: Registry::RunRecord).returns(T::Array[String]) }
      def ancestors(run)
        fixed = T.let([], T::Array[String])
        parent_id = run.lineage.parent_run_id
        MAX_DEPTH.times do
          parent = parent_id && @store.get_run(parent_id)
          break if parent.nil?

          fixed << parent.run_id if !Registry::Ledger::ACTIVE_STATUSES.include?(parent.status) && reconcile(parent)
          parent_id = parent.lineage.parent_run_id
        end
        fixed
      end

      # True when the run's row differed from the ledger and was corrected.
      sig { params(run: Registry::RunRecord).returns(T::Boolean) }
      def reconcile(run) # rubocop:disable Naming/PredicateMethod
        ledger = @store.spend_for_run(run.run_id)
        return false if ledger == run.spend_usd_micros

        @store.update_run(run.run_id, { spend_usd_micros: ledger })
        settled = @store.settle_quota(run_id: run.run_id, actual_usd_micros: ledger)
        @store.record_audit(Registry::AuditEvent.new(
                              run_id: run.run_id, kind: "reaper.spend_reconciled", actor: "reaper",
                              detail: { "run_spend_usd_micros" => run.spend_usd_micros,
                                        "ledger_spend_usd_micros" => ledger, "quota_settled" => settled },
                              created_at: @clock.call.iso8601
                            ))
        true
      end

      private

      sig do
        params(run_id: String, errors: T::Hash[String, String], blk: T.proc.returns(T::Boolean)).returns(T::Boolean)
      end
      def safely(run_id, errors, &blk)
        blk.call
      rescue StandardError => e
        errors[run_id] = "#{e.class}: #{e.message}"
        false
      end

      sig { params(cursor: T.nilable(Registry::CursorRecord), key: Registry::RunKey).void }
      def advance(cursor, key)
        record = Registry::CursorRecord.new(key: CURSOR, value: JSON.generate(key), updated_at: @clock.call.iso8601)
        @store.put_cursor(record, expected_version: cursor&.version) # a lost race leaves the other's position
      end

      sig { params(value: T.nilable(String)).returns(T.nilable(Registry::RunKey)) }
      def parse(value)
        time, run_id = JSON.parse(value.to_s)
        time.is_a?(String) && run_id.is_a?(String) ? [time, run_id] : nil
      rescue JSON::ParserError
        nil
      end

      sig { returns(Integer) }
      def epoch_ms
        now = @clock.call
        (now.to_i * 1000) + (now.nsec / 1_000_000)
      end

      sig { params(epoch_ms: Integer).returns(String) }
      def iso(epoch_ms) = Time.at(epoch_ms / 1000, epoch_ms % 1000, :millisecond).utc.iso8601
    end
  end
end

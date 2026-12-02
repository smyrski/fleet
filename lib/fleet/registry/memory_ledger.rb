# typed: strict
# frozen_string_literal: true

require "fleet/registry/ledger"
require "fleet/registry/store"

module Fleet
  module Registry
    # Mutex-guarded ledger for `MemoryStore`: the same semantics as the database ledger's
    # row locks, for local runs and tests only (design §8.8a).
    class MemoryLedger < Ledger
      extend T::Sig

      Bucket = T.type_alias { [Integer, Integer, Integer] } # tokens, remainder, updated_at_ms

      # A trigger-event receipt: the run it admitted, when it was claimed, and when it was
      # last leased for a restart and consumed (see Ledger#redeliver), epoch milliseconds.
      class Receipt < T::Struct
        const :run_id, String
        const :claimed_at_ms, Integer
        prop :consumed_at_ms, T.nilable(Integer)
        prop :restarting_at_ms, T.nilable(Integer)
      end

      sig { params(store: Store).void }
      def initialize(store:)
        super()
        @store = store
        @mutex = T.let(Mutex.new, Mutex)
        @quota = T.let({}, T::Hash[String, QuotaEntryRecord])
        @cursors = T.let({}, T::Hash[String, CursorRecord])
        @buckets = T.let({}, T::Hash[String, Bucket])
        @receipts = T.let({}, T::Hash[String, Receipt])
      end

      sig do
        override.params(agent: Contracts::AgentRef, run_id: String, amount_usd_micros: Integer, caps: QuotaCaps,
                        now: String).returns(QuotaDecision)
      end
      def reserve_quota(agent:, run_id:, amount_usd_micros:, caps:, now:)
        @mutex.synchronize do
          usage = usage_locked(agent, now)
          next QuotaDecision.new(ok: true, reason: "already reserved", usage: usage) if @quota.key?(run_id)

          reason = Ledger.cap_exceeded(usage, amount_usd_micros, caps, team: agent.team)
          next QuotaDecision.new(ok: false, reason: reason, usage: usage) if reason

          @quota[run_id] = QuotaEntryRecord.new(run_id: run_id, agent: agent, amount_usd_micros: amount_usd_micros,
                                                created_at: now)
          QuotaDecision.new(ok: true, usage: usage)
        end
      end

      sig { override.params(run_id: String, actual_usd_micros: Integer).returns(T::Boolean) }
      def settle_quota(run_id:, actual_usd_micros:)
        @mutex.synchronize { settle_locked(run_id, actual_usd_micros) }
      end

      sig { override.params(agent: Contracts::AgentRef, now: String).returns(QuotaUsage) }
      def quota_usage(agent:, now:)
        @mutex.synchronize { usage_locked(agent, now) }
      end

      sig { override.params(team: String, now: String).returns(TeamUsage) }
      def team_quota_usage(team:, now:)
        @mutex.synchronize { team_usage_locked(team, now) }
      end

      sig do
        override.params(record: RunRecord, max_parallel: Integer, now_ms: Integer, window_ms: Integer)
                .returns(Admission)
      end
      def admit_run(record, max_parallel:, now_ms:, window_ms:)
        @mutex.synchronize do
          next Admission.new(status: Admission::ADMITTED) unless @store.get_run(record.run_id).nil?

          receipt = live_receipt(record.trigger_id, now_ms, window_ms)
          next Admission.new(status: Admission::DUPLICATE, owner_run_id: receipt.run_id) if receipt

          active = @store.runs_for_agent(record.agent, statuses: ACTIVE_STATUSES).size
          next Admission.new(status: Admission::FULL) if active >= max_parallel

          @receipts[record.trigger_id] = Receipt.new(run_id: record.run_id, claimed_at_ms: now_ms)
          @store.create_run(record)
          Admission.new(status: Admission::ADMITTED)
        end
      end

      sig { override.params(event_id: String, run_id: String).returns(T::Boolean) }
      def release_receipt(event_id:, run_id:)
        @mutex.synchronize do
          next false unless @receipts[event_id]&.run_id == run_id

          @receipts.delete(event_id)
          true
        end
      end

      sig { override.params(event_id: String, run_id: String, now_ms: Integer).returns(T::Boolean) }
      def consume_receipt(event_id:, run_id:, now_ms:)
        @mutex.synchronize do
          receipt = @receipts[event_id]
          next false if receipt.nil? || receipt.run_id != run_id

          receipt.consumed_at_ms = now_ms
          true
        end
      end

      sig do
        override.params(event_id: String, workflow_id: String, now_ms: Integer, window_ms: Integer,
                        lease_ms: Integer).returns(Redelivery)
      end
      def redeliver(event_id:, workflow_id:, now_ms:, window_ms:, lease_ms:)
        @mutex.synchronize do
          receipt = live_receipt(event_id, now_ms, window_ms)
          next Redelivery.new(status: Redelivery::NONE) if receipt.nil?

          run = @store.get_run(receipt.run_id)
          status = Ledger.redelivery(consumed_at_ms: receipt.consumed_at_ms, run_status: run&.status,
                                     run_workflow_id: run&.workflow_id, workflow_id: workflow_id, now_ms: now_ms,
                                     last_start_ms: [receipt.claimed_at_ms, receipt.restarting_at_ms || 0].max,
                                     lease_ms: lease_ms)
          receipt.restarting_at_ms = now_ms if status == Redelivery::RESTART
          Redelivery.new(status: status, owner_run_id: receipt.run_id)
        end
      end

      sig do
        override.params(run_id: String, from_status: String, outcome: Contracts::RunOutcome, finished_at: String,
                        quiet_since_ms: T.nilable(Integer)).returns(OrphanClose)
      end
      def close_orphaned_run(run_id:, from_status:, outcome:, finished_at:, quiet_since_ms: nil)
        @mutex.synchronize do
          run = @store.get_run(run_id)
          next OrphanClose.new(closed: false) if run.nil? || run.status != from_status
          next OrphanClose.new(closed: false) unless ACTIVE_STATUSES.include?(from_status)

          receipt = @receipts[run.trigger_id]
          mine = receipt&.run_id == run_id ? receipt : nil
          if mine && from_status == Contracts::RunStatus::PENDING &&
             Ledger.started_since?(consumed_at_ms: mine.consumed_at_ms, restarting_at_ms: mine.restarting_at_ms,
                                   quiet_since_ms: quiet_since_ms)
            next OrphanClose.new(closed: false)
          end

          @store.update_run(run_id, { status: outcome.status, finished_at: finished_at, outcome: outcome.to_h,
                                      spend_usd_micros: outcome.spend_usd_micros })
          @receipts.delete(run.trigger_id) if mine
          OrphanClose.new(closed: true, settled: settle_locked(run_id, outcome.spend_usd_micros), released: !mine.nil?)
        end
      end

      sig { override.params(expired_at_ms: Integer, limit: Integer).returns(Integer) }
      def prune_receipts(expired_at_ms:, limit:)
        @mutex.synchronize do
          expired = @receipts.select { |_, receipt| receipt.claimed_at_ms <= expired_at_ms }
                             .sort_by { |_, receipt| receipt.claimed_at_ms }.first(limit).map(&:first)
          expired.each { |event_id| @receipts.delete(event_id) }
          expired.size
        end
      end

      sig { override.params(key: String).returns(T.nilable(CursorRecord)) }
      def get_cursor(key)
        @mutex.synchronize { @cursors[key] }
      end

      sig { override.params(record: CursorRecord, expected_version: T.nilable(Integer)).returns(T::Boolean) }
      def put_cursor(record, expected_version:)
        @mutex.synchronize do
          current = @cursors[record.key]
          next false unless current&.version == expected_version

          version = expected_version.nil? ? 0 : expected_version + 1
          @cursors[record.key] = CursorRecord.from_hash(record.to_h.merge("version" => version))
          true
        end
      end

      sig { override.params(key: String, per_minute: Integer, now_ms: Integer).returns(T::Boolean) }
      def take_rate_token(key, per_minute:, now_ms:)
        @mutex.synchronize do
          tokens, remainder, updated = @buckets.fetch(key) { [per_minute, 0, now_ms] }
          allowed, tokens, remainder = TokenBucket.take(tokens: tokens, remainder: remainder,
                                                        elapsed_ms: now_ms - updated, per_minute: per_minute)
          @buckets[key] = [tokens, remainder, [now_ms, updated].max]
          allowed
        end
      end

      private

      sig { params(event_id: String, now_ms: Integer, window_ms: Integer).returns(T.nilable(Receipt)) }
      def live_receipt(event_id, now_ms, window_ms)
        receipt = @receipts[event_id]
        receipt && receipt.claimed_at_ms > now_ms - window_ms ? receipt : nil
      end

      sig { params(run_id: String, actual_usd_micros: Integer).returns(T::Boolean) }
      def settle_locked(run_id, actual_usd_micros) # rubocop:disable Naming/PredicateMethod
        entry = @quota[run_id]
        return false if entry.nil?

        @quota[run_id] = QuotaEntryRecord.from_hash(entry.to_h.merge("amount_usd_micros" => actual_usd_micros,
                                                                     "settled" => true))
        true
      end

      sig { params(agent: Contracts::AgentRef, now: String).returns(QuotaUsage) }
      def usage_locked(agent, now)
        mine = @quota.values.select { |e| e.agent.team == agent.team && e.agent.name == agent.name }
        team = team_usage_locked(agent.team, now)
        QuotaUsage.new(
          daily_usd_micros: since(mine, Ledger.day_start(now)),
          monthly_usd_micros: since(mine, Ledger.month_start(now)),
          reserved_usd_micros: mine.reject(&:settled).sum(0, &:amount_usd_micros),
          team_daily_usd_micros: team.daily_usd_micros, team_monthly_usd_micros: team.monthly_usd_micros,
          platform_daily_usd_micros: since(@quota.values, Ledger.day_start(now))
        )
      end

      sig { params(team: String, now: String).returns(TeamUsage) }
      def team_usage_locked(team, now)
        ours = @quota.values.select { |e| e.agent.team == team }
        TeamUsage.new(daily_usd_micros: since(ours, Ledger.day_start(now)),
                      monthly_usd_micros: since(ours, Ledger.month_start(now)))
      end

      # The integer sum of the entries created at or after `start`.
      sig { params(entries: T::Array[QuotaEntryRecord], start: String).returns(Integer) }
      def since(entries, start)
        entries.select { |e| e.created_at >= start }.sum(0, &:amount_usd_micros)
      end
    end
  end
end

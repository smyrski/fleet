# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/money"
require "fleet/registry/records"
require "fleet/registry/token_bucket"

module Fleet
  module Registry
    # The admission state of the registry (design §8.8a, §13): quota reservations, the
    # per-agent `max_parallel` gate with its trigger-event receipts, database-poller cursors,
    # and per-source rate limits.
    # Every method is atomic for its natural key: the database implementation takes a row
    # lock or compare-and-sets, the in-memory one holds a mutex. A gateway replica makes
    # no admission decision from anything outside this object.
    class Ledger
      extend T::Sig
      extend T::Helpers

      abstract!

      # Run statuses that count toward `max_parallel`.
      ACTIVE_STATUSES = T.let(
        [Contracts::RunStatus::PENDING, Contracts::RunStatus::RUNNING, Contracts::RunStatus::WAITING_HUMAN,
         Contracts::RunStatus::WAITING_APPROVAL].freeze, T::Array[String]
      )

      # ---- quotas

      # Reserves `amount_usd_micros` for `run_id` unless it would push a spend over one of
      # `caps` (nil: no cap): the agent's settled spend plus open reservations against its
      # daily and monthly quotas, every agent of its team's together against the team's
      # daily and monthly caps, and every agent's together against the platform daily cap.
      # Every amount is integer micro-USD, so the comparison is exact. Idempotent on run_id:
      # a second reservation for the same run is accepted without counting twice.
      sig do
        abstract.params(agent: Contracts::AgentRef, run_id: String, amount_usd_micros: Integer, caps: QuotaCaps,
                        now: String).returns(QuotaDecision)
      end
      def reserve_quota(agent:, run_id:, amount_usd_micros:, caps:, now:); end

      # Replaces the run's reservation with what it actually spent. False when the run had
      # no reservation (it started without quotas).
      sig { abstract.params(run_id: String, actual_usd_micros: Integer).returns(T::Boolean) }
      def settle_quota(run_id:, actual_usd_micros:); end

      sig { abstract.params(agent: Contracts::AgentRef, now: String).returns(QuotaUsage) }
      def quota_usage(agent:, now:); end

      # What the team's agents together used in the current UTC day and month.
      sig { abstract.params(team: String, now: String).returns(TeamUsage) }
      def team_quota_usage(team:, now:); end

      # ---- admission

      # Creates the pending run unless its trigger event already started a run or the agent
      # already has `max_parallel` active runs. The event's receipt (keyed by
      # `record.trigger_id`, stamped `now_ms`), the count, and the insert happen under one
      # lock, so two replicas cannot both admit one event or the last slot. A receipt older
      # than `window_ms` has expired and is replaced. Checks run in that order: a duplicate
      # is reported even when the agent is full. `admitted` also when the run already existed.
      sig do
        abstract.params(record: RunRecord, max_parallel: Integer, now_ms: Integer, window_ms: Integer)
                .returns(Admission)
      end
      def admit_run(record, max_parallel:, now_ms:, window_ms:); end

      # Drops the receipt `run_id` holds for `event_id` (the run never started, so a retry of
      # the event must be admitted). False when that run holds no such receipt.
      sig { abstract.params(event_id: String, run_id: String).returns(T::Boolean) }
      def release_receipt(event_id:, run_id:); end

      # The receipt is the event's idempotency token. It is `claimed` from admission until
      # Temporal confirms a workflow for the run, then `consumed` (stamped `now_ms`). Marks
      # the receipt `run_id` holds for `event_id` consumed; false when it holds none.
      sig { abstract.params(event_id: String, run_id: String, now_ms: Integer).returns(T::Boolean) }
      def consume_receipt(event_id:, run_id:, now_ms:); end

      # Decides a re-sent event whose id may already hold a receipt (see Redelivery), under
      # the receipt's row lock. A receipt that is live (inside `window_ms`), not consumed,
      # whose owner run is still `pending` with workflow `workflow_id`, and whose last start
      # (the claim at admission or an earlier restart) began at least `lease_ms` ago is
      # leased to this caller for a restart: it is stamped `restarting_at_ms = now_ms`, so a
      # concurrent copy of the event gets `busy` and the reaper leaves the run open (see
      # `close_orphaned_run`). The lease is never held across the Temporal call.
      sig do
        abstract.params(event_id: String, workflow_id: String, now_ms: Integer, window_ms: Integer,
                        lease_ms: Integer).returns(Redelivery)
      end
      def redeliver(event_id:, workflow_id:, now_ms:, window_ms:, lease_ms:); end

      # Closes a run its workflow left open (the reaper's orphan path, design §8.7) with
      # `outcome`, and in the same step settles its reservation to `outcome.spend_usd_micros`
      # and releases the receipt it holds for its trigger event, which frees its
      # `max_parallel` slot, its quota, and a retry of that event. Compare-and-set on the
      # status: the run is closed only while it is still `from_status` (the status the
      # caller judged it in, one of ACTIVE_STATUSES), so of two concurrent callers exactly
      # one closes and settles, and a run that moved on meanwhile (or does not exist) is left
      # untouched. A `pending` run is also left untouched while its receipt (locked here, as
      # `redeliver` locks it) records a restart begun or a start confirmed after
      # `quiet_since_ms`: a re-sent copy of its event may have started its workflow after the
      # caller asked Temporal about it.
      sig do
        abstract.params(run_id: String, from_status: String, outcome: Contracts::RunOutcome, finished_at: String,
                        quiet_since_ms: T.nilable(Integer)).returns(OrphanClose)
      end
      def close_orphaned_run(run_id:, from_status:, outcome:, finished_at:, quiet_since_ms: nil); end

      # Deletes at most `limit` trigger-event receipts claimed at or before `expired_at_ms`
      # (they no longer dedupe anything, see `admit_run`), oldest first. Returns how many
      # went, so a caller can stop once a batch comes back short.
      sig { abstract.params(expired_at_ms: Integer, limit: Integer).returns(Integer) }
      def prune_receipts(expired_at_ms:, limit:); end

      # ---- cursors

      sig { abstract.params(key: String).returns(T.nilable(CursorRecord)) }
      def get_cursor(key); end

      # Compare-and-set: with `expected_version` nil the cursor is created only if absent
      # (stored at version 0); otherwise it is replaced only while its version still equals
      # `expected_version` (stored at version + 1). False when the comparison failed.
      sig { abstract.params(record: CursorRecord, expected_version: T.nilable(Integer)).returns(T::Boolean) }
      def put_cursor(record, expected_version:); end

      # ---- rate limits

      # Takes one token from the bucket for `key` (capacity and refill `per_minute`, see
      # TokenBucket) at `now_ms` epoch milliseconds. False when the bucket is empty.
      sig { abstract.params(key: String, per_minute: Integer, now_ms: Integer).returns(T::Boolean) }
      def take_rate_token(key, per_minute:, now_ms:); end

      # ---- shared arithmetic

      # The `redeliver` decision for a live receipt: `consumed_at_ms` and `last_start_ms`
      # (the later of its claim and its last restart) from the receipt, and the owner run's
      # status and workflow id (nil when the run is gone).
      sig do
        params(consumed_at_ms: T.nilable(Integer), last_start_ms: Integer, run_status: T.nilable(String),
               run_workflow_id: T.nilable(String), workflow_id: String, now_ms: Integer, lease_ms: Integer)
          .returns(String)
      end
      def self.redelivery(consumed_at_ms:, last_start_ms:, run_status:, run_workflow_id:, workflow_id:, now_ms:, # rubocop:disable Metrics/ParameterLists
                          lease_ms:)
        started = consumed_at_ms || run_status != Contracts::RunStatus::PENDING || run_workflow_id != workflow_id
        return Redelivery::DUPLICATE if started
        return Redelivery::BUSY if last_start_ms > now_ms - lease_ms

        Redelivery::RESTART
      end

      # Whether a receipt records a restart begun or a start confirmed after `quiet_since_ms`
      # (never, without a cutoff), which keeps the reaper off its pending run.
      sig do
        params(consumed_at_ms: T.nilable(Integer), restarting_at_ms: T.nilable(Integer),
               quiet_since_ms: T.nilable(Integer)).returns(T::Boolean)
      end
      def self.started_since?(consumed_at_ms:, restarting_at_ms:, quiet_since_ms:)
        return false if quiet_since_ms.nil?

        [consumed_at_ms, restarting_at_ms].compact.any? { |at| at > quiet_since_ms }
      end

      # ISO8601 UTC timestamps compare lexicographically, so windows are string prefixes.
      sig { params(now: String).returns(String) }
      def self.day_start(now)
        "#{now[0, 10]}T00:00:00Z"
      end

      sig { params(now: String).returns(String) }
      def self.month_start(now)
        "#{now[0, 7]}-01T00:00:00Z"
      end

      # The reason a reservation of `amount_micros` by an agent of `team` must be refused, or
      # nil when it fits. The agent's own quotas are checked first, then the team's caps, then
      # the platform's, so the reason names the narrowest cap that refused it.
      sig do
        params(usage: QuotaUsage, amount_micros: Integer, caps: QuotaCaps, team: String).returns(T.nilable(String))
      end
      def self.cap_exceeded(usage, amount_micros, caps, team:)
        [["daily quota", caps.daily_micros, usage.daily_usd_micros],
         ["monthly quota", caps.monthly_micros, usage.monthly_usd_micros],
         ["team #{team} daily quota", caps.team_daily_micros, usage.team_daily_usd_micros],
         ["team #{team} monthly quota", caps.team_monthly_micros, usage.team_monthly_usd_micros],
         ["platform daily cap", caps.platform_daily_micros, usage.platform_daily_usd_micros]].each do |label, cap, used|
          next if cap.nil? || used + amount_micros <= cap

          return "#{label} #{usd(cap)} exceeded: #{usd(used)} used, #{usd(amount_micros)} requested"
        end
        nil
      end

      # Six decimals, so the message shows the exact amounts compared.
      sig { params(micros: Integer).returns(String) }
      def self.usd(micros)
        Money.format_usd(micros, places: Money::MAX_DECIMALS)
      end
    end
  end
end

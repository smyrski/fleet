# typed: strict
# frozen_string_literal: true

require "fleet/registry/records"
require "fleet/registry/ledger"
require "fleet/registry/releases"
require "fleet/registry/mount_tokens"
require "fleet/registry/approval_tokens"
require "fleet/registry/streams"

module Fleet
  module Registry
    # The registry interface. `MemoryStore` backs tests and `fleet run --local`;
    # `ActiveRecordStore` backs Postgres in deployments. Every method is idempotent on its
    # natural key so Temporal activity retries are safe. Admission state (quotas, the
    # `max_parallel` gate, poller cursors, rate limits) lives in the store's `Ledger`; the
    # methods below delegate to it so callers see one interface.
    class Store
      extend T::Sig
      extend T::Helpers

      abstract!

      # ---- agents
      sig { abstract.params(record: AgentVersionRecord).void }
      def register_agent_version(record); end

      sig { abstract.params(agent: Contracts::AgentRef, bundle_hash: T.nilable(String)).returns(T.nilable(AgentVersionRecord)) }
      def find_agent_version(agent, bundle_hash: nil); end

      sig { abstract.returns(T::Array[AgentVersionRecord]) }
      def active_agent_versions; end

      # ---- triggers
      sig { abstract.params(record: TriggerEventRecord).void }
      def record_trigger_event(record); end

      # ---- runs
      sig { abstract.params(record: RunRecord).void }
      def create_run(record); end

      sig { abstract.params(run_id: String).returns(T.nilable(RunRecord)) }
      def get_run(run_id); end

      sig { abstract.params(run_id: String, changes: T::Hash[Symbol, T.untyped]).returns(RunRecord) }
      def update_run(run_id, changes); end

      sig { abstract.params(agent: Contracts::AgentRef, statuses: T::Array[String]).returns(T::Array[RunRecord]) }
      def runs_for_agent(agent, statuses: []); end

      # The run's subagents (lineage.parent_run_id), oldest first by started_at, run_id.
      sig { abstract.params(run_id: String).returns(T::Array[RunRecord]) }
      def child_runs(run_id); end

      # The reaper's scans (design §8.7) page through runs a bounded batch per tick by a
      # `RunKey` cursor, so a backlog drains over several ticks and none is skipped.

      # Active runs (Ledger::ACTIVE_STATUSES) ordered by (started_at, run_id), strictly after
      # `after` when given, at most `limit`.
      sig { abstract.params(after: T.nilable(RunKey), limit: Integer).returns(T::Array[RunRecord]) }
      def active_runs(after:, limit:); end

      # Closed runs finished at or before `through`, ordered by (finished_at, run_id), strictly
      # after `after` when given, at most `limit`.
      sig { abstract.params(after: T.nilable(RunKey), through: String, limit: Integer).returns(T::Array[RunRecord]) }
      def finished_runs(after:, through:, limit:); end

      # ---- transcript
      sig { abstract.params(record: MessageRecord).void }
      def append_message(record); end

      sig { abstract.params(run_id: String, epoch: T.nilable(Integer)).returns(T::Array[MessageRecord]) }
      def messages(run_id, epoch: nil); end

      # ---- tool calls
      sig { abstract.params(record: ToolCallRecord).void }
      def record_tool_call(record); end

      sig { abstract.params(idempotency_key: String).returns(T.nilable(ToolCallRecord)) }
      def find_tool_call(idempotency_key); end

      # Every recorded call of one run, by turn, in the order each turn recorded them.
      sig { abstract.params(run_id: String).returns(T::Array[ToolCallRecord]) }
      def tool_calls_for_run(run_id); end

      # ---- cost
      sig { abstract.params(record: CostRecord).void }
      def record_cost(record); end

      # Micro-USD: the integer sum of the cost rows of the run and all its descendants (by
      # lineage parent), plus any row naming it as root.
      sig { abstract.params(run_id: String).returns(Integer) }
      def spend_for_run(run_id); end

      # Micro-USD: the integer sum of the agent's cost rows since `since`.
      sig { abstract.params(agent: Contracts::AgentRef, since: String).returns(Integer) }
      def spend_for_agent(agent, since:); end

      # ---- approvals
      sig { abstract.params(record: ApprovalRecord).void }
      def record_approval(record); end

      sig { abstract.params(request_id: String).returns(T.nilable(ApprovalRecord)) }
      def find_approval(request_id); end

      # Every approval of one run, oldest first.
      sig { abstract.params(run_id: String).returns(T::Array[ApprovalRecord]) }
      def approvals_for_run(run_id); end

      # Records `decision` on its request only while the request is undecided, in one
      # conditional write (Postgres: UPDATE ... WHERE decision IS NULL), so two deciders racing
      # cannot both win. True when this call recorded it; false when the request is unknown
      # or was already decided (read it again to see by whom).
      sig { abstract.params(decision: Contracts::ApprovalDecision).returns(T::Boolean) }
      def decide_approval(decision); end

      # Replaces an undecided request (a renewed expiry) in one conditional write, so a
      # decision recorded meanwhile is never overwritten. True when the request was renewed;
      # false when it is unknown or already decided.
      sig { abstract.params(request: Contracts::ApprovalRequest).returns(T::Boolean) }
      def renew_approval(request); end

      # ---- audit
      sig { abstract.params(event: AuditEvent).void }
      def record_audit(event); end

      sig { abstract.params(run_id: String).returns(T::Array[AuditEvent]) }
      def audit_for_run(run_id); end

      # Audit kinds a run has at most one of, enforced by the registry (a partial unique
      # index on Postgres), so concurrent writers race on the insert, not on a read first.
      ONCE_PER_RUN_KINDS = ["slack.thread"].freeze

      # Records the event unless its run already has one of its kind; true when this call
      # recorded it. Only for ONCE_PER_RUN_KINDS and events with a run.
      sig { abstract.params(event: AuditEvent).returns(T::Boolean) }
      def record_audit_once(event); end

      # ---- blobs (large tool output, bundles)
      sig { abstract.params(bytes: String, content_type: String).returns(String) }
      def put_blob(bytes, content_type: "application/octet-stream"); end

      sig { abstract.params(ref: String).returns(T.nilable(String)) }
      def get_blob(ref); end

      # ---- admission state (see Ledger for the semantics)
      sig { abstract.returns(Ledger) }
      def ledger; end

      # ---- versions, rollouts and evals (see Releases)
      sig { abstract.returns(Releases) }
      def releases; end

      # ---- run-scoped bearers for the platform tool service mounts (see MountTokens)
      sig { abstract.returns(MountTokens) }
      def mount_tokens; end

      # ---- single-use approval tokens for tool service calls (see ApprovalTokens)
      sig { abstract.returns(ApprovalTokens) }
      def approval_tokens; end

      # ---- run streams and findings (see Streams)
      sig { abstract.returns(Streams) }
      def streams; end

      # Reserves under the agent's quotas and, when given, its team's caps and the platform
      # daily cap (see Ledger#reserve_quota).
      sig do
        params(agent: Contracts::AgentRef, run_id: String, amount_usd_micros: Integer,
               daily_cap_micros: T.nilable(Integer), monthly_cap_micros: T.nilable(Integer), now: String,
               platform_daily_cap_micros: T.nilable(Integer), team_daily_cap_micros: T.nilable(Integer),
               team_monthly_cap_micros: T.nilable(Integer))
          .returns(QuotaDecision)
      end
      def reserve_quota(agent:, run_id:, amount_usd_micros:, daily_cap_micros:, monthly_cap_micros:, now:, # rubocop:disable Metrics/ParameterLists
                        platform_daily_cap_micros: nil, team_daily_cap_micros: nil, team_monthly_cap_micros: nil)
        caps = QuotaCaps.new(daily_micros: daily_cap_micros, monthly_micros: monthly_cap_micros,
                             team_daily_micros: team_daily_cap_micros, team_monthly_micros: team_monthly_cap_micros,
                             platform_daily_micros: platform_daily_cap_micros)
        ledger.reserve_quota(agent: agent, run_id: run_id, amount_usd_micros: amount_usd_micros, caps: caps, now: now)
      end

      sig { params(run_id: String, actual_usd_micros: Integer).returns(T::Boolean) }
      def settle_quota(run_id:, actual_usd_micros:)
        ledger.settle_quota(run_id: run_id, actual_usd_micros: actual_usd_micros)
      end

      sig { params(agent: Contracts::AgentRef, now: String).returns(QuotaUsage) }
      def quota_usage(agent:, now:)
        ledger.quota_usage(agent: agent, now: now)
      end

      sig { params(team: String, now: String).returns(TeamUsage) }
      def team_quota_usage(team:, now:)
        ledger.team_quota_usage(team: team, now: now)
      end

      sig { params(record: RunRecord, max_parallel: Integer, now_ms: Integer, window_ms: Integer).returns(Admission) }
      def admit_run(record, max_parallel:, now_ms:, window_ms:)
        ledger.admit_run(record, max_parallel: max_parallel, now_ms: now_ms, window_ms: window_ms)
      end

      sig { params(event_id: String, run_id: String).returns(T::Boolean) }
      def release_receipt(event_id:, run_id:)
        ledger.release_receipt(event_id: event_id, run_id: run_id)
      end

      sig do
        params(run_id: String, from_status: String, outcome: Contracts::RunOutcome, finished_at: String,
               quiet_since_ms: T.nilable(Integer)).returns(OrphanClose)
      end
      def close_orphaned_run(run_id:, from_status:, outcome:, finished_at:, quiet_since_ms: nil)
        ledger.close_orphaned_run(run_id: run_id, from_status: from_status, outcome: outcome, finished_at: finished_at,
                                  quiet_since_ms: quiet_since_ms)
      end

      sig { params(event_id: String, run_id: String, now_ms: Integer).returns(T::Boolean) }
      def consume_receipt(event_id:, run_id:, now_ms:)
        ledger.consume_receipt(event_id: event_id, run_id: run_id, now_ms: now_ms)
      end

      sig do
        params(event_id: String, workflow_id: String, now_ms: Integer, window_ms: Integer, lease_ms: Integer)
          .returns(Redelivery)
      end
      def redeliver(event_id:, workflow_id:, now_ms:, window_ms:, lease_ms:)
        ledger.redeliver(event_id: event_id, workflow_id: workflow_id, now_ms: now_ms, window_ms: window_ms,
                         lease_ms: lease_ms)
      end

      sig { params(expired_at_ms: Integer, limit: Integer).returns(Integer) }
      def prune_receipts(expired_at_ms:, limit:)
        ledger.prune_receipts(expired_at_ms: expired_at_ms, limit: limit)
      end

      sig { params(key: String).returns(T.nilable(CursorRecord)) }
      def get_cursor(key)
        ledger.get_cursor(key)
      end

      sig { params(record: CursorRecord, expected_version: T.nilable(Integer)).returns(T::Boolean) }
      def put_cursor(record, expected_version:)
        ledger.put_cursor(record, expected_version: expected_version)
      end

      sig { params(key: String, per_minute: Integer, now_ms: Integer).returns(T::Boolean) }
      def take_rate_token(key, per_minute:, now_ms:)
        ledger.take_rate_token(key, per_minute: per_minute, now_ms: now_ms)
      end

      private

      sig { params(event: AuditEvent).void }
      def once!(event)
        return if ONCE_PER_RUN_KINDS.include?(event.kind) && !event.run_id.nil?

        raise ArgumentError, "#{event.kind} is not a once-per-run audit kind (or the event has no run)"
      end
    end
  end
end

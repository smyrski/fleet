# typed: strict
# frozen_string_literal: true

require "fleet/contracts"

module Fleet
  module Registry
    # Rows of the registry (design §4, §13, §16). Timestamps are ISO8601 strings so the
    # same records serialize identically through Temporal, HTTP, and the database.
    class AgentVersionRecord < T::Struct
      include Contracts::Serializable

      const :team, String
      const :name, String
      const :bundle_hash, String
      const :bundle_uri, String
      const :commit_sha, T.nilable(String), default: nil
      const :plan, Contracts::RunPlan
      const :triggers, T::Array[T::Hash[String, T.untyped]], default: [] # agent.yaml spec.triggers, verbatim
      const :active, T::Boolean, default: true
      const :created_at, String
    end

    class TriggerEventRecord < T::Struct
      include Contracts::Serializable

      const :event, Contracts::TriggerEvent
      const :accepted, T::Boolean
      const :run_id, T.nilable(String), default: nil
      const :reason, String, default: ""
    end

    class RunRecord < T::Struct
      include Contracts::Serializable

      const :run_id, String
      const :agent, Contracts::AgentRef
      const :bundle_hash, String
      const :trigger_id, String
      const :lineage, Contracts::Lineage
      const :status, String
      const :started_at, String
      const :finished_at, T.nilable(String), default: nil
      const :outcome, T.nilable(Contracts::RunOutcome), default: nil
      const :turns, Integer, default: 0
      const :tool_calls, Integer, default: 0
      const :spend_usd_micros, Integer, default: 0
      const :epoch, Integer, default: 0 # incremented on compaction
      # The Temporal workflow the run executes in and its namespace, recorded by whoever
      # creates the run (design §8.7). Nil on rows written before they were recorded.
      const :workflow_id, T.nilable(String), default: nil
      const :workflow_namespace, T.nilable(String), default: nil
    end

    class MessageRecord < T::Struct
      include Contracts::Serializable

      const :id, String
      const :run_id, String
      const :epoch, Integer
      const :seq, Integer
      const :role, String                         # system | user | assistant | tool
      const :content, String, default: ""
      const :tool_calls, T::Array[Contracts::ToolCall], default: []
      const :tool_call_id, T.nilable(String), default: nil
      const :content_ref, T.nilable(String), default: nil
      const :created_at, String
    end

    class ToolCallRecord < T::Struct
      include Contracts::Serializable

      const :run_id, String
      const :turn, Integer
      const :call, Contracts::ToolCall
      const :idempotency_key, String
      const :source, T.nilable(String), default: nil
      const :server, T.nilable(String), default: nil
      const :status, String                       # started | awaiting_approval | finished | denied | failed
      const :result_status, T.nilable(String), default: nil
      const :decision, T.nilable(Contracts::PolicyDecision), default: nil
      const :approval_id, T.nilable(String), default: nil
      const :duration_ms, Integer, default: 0
      const :result_sha256, T.nilable(String), default: nil
      const :result_ref, T.nilable(String), default: nil
      const :credentials_used, T::Array[String], default: []
      const :created_at, String
    end

    class CostRecord < T::Struct
      include Contracts::Serializable

      const :run_id, String
      const :turn, Integer
      const :agent, Contracts::AgentRef
      const :root_run_id, String
      const :provider, String
      const :model, String
      const :usage, Contracts::Usage
      const :cost_usd_micros, Integer
      const :latency_ms, Integer, default: 0
      const :trigger_source, String, default: ""
      const :created_at, String
    end

    class AuditEvent < T::Struct
      include Contracts::Serializable

      const :run_id, T.nilable(String), default: nil
      const :kind, String                         # trigger_accepted | run_started | tool_call | credential_issued | ...
      const :actor, String, default: "platform"
      const :detail, T::Hash[String, T.untyped], default: {}
      const :created_at, String
    end

    class ApprovalRecord < T::Struct
      include Contracts::Serializable

      const :request, Contracts::ApprovalRequest
      const :decision, T.nilable(Contracts::ApprovalDecision), default: nil
      const :created_at, String
    end

    # One row of the per-agent quota ledger (design §13): a reservation of `max_usd` taken
    # before a run starts, replaced by the actual spend when the run settles. Keyed by run.
    class QuotaEntryRecord < T::Struct
      include Contracts::Serializable

      const :run_id, String
      const :agent, Contracts::AgentRef
      const :amount_usd_micros, Integer
      const :settled, T::Boolean, default: false
      const :created_at, String
    end

    # Spend an agent has used (settled plus reserved) in the current UTC day and month, the
    # open reservations on their own, what every agent of its team together used in the day
    # and month (the team caps' measure), and what every agent together used today (the
    # platform cap's measure).
    class QuotaUsage < T::Struct
      include Contracts::Serializable

      const :daily_usd_micros, Integer, default: 0
      const :monthly_usd_micros, Integer, default: 0
      const :reserved_usd_micros, Integer, default: 0
      const :team_daily_usd_micros, Integer, default: 0
      const :team_monthly_usd_micros, Integer, default: 0
      const :platform_daily_usd_micros, Integer, default: 0
    end

    # Spend every agent of one team has used (settled plus reserved) in the current UTC day
    # and month: what the team caps compare against (design §13).
    class TeamUsage < T::Struct
      include Contracts::Serializable

      const :daily_usd_micros, Integer, default: 0
      const :monthly_usd_micros, Integer, default: 0
    end

    # The caps one reservation is checked against, in micro-USD (nil: no cap): the agent's
    # `quotas`, its team's platform-owned caps, and the platform daily cap. A cap the trigger
    # bypasses (a critical one) is nil here.
    class QuotaCaps < T::Struct
      const :daily_micros, T.nilable(Integer), default: nil
      const :monthly_micros, T.nilable(Integer), default: nil
      const :team_daily_micros, T.nilable(Integer), default: nil
      const :team_monthly_micros, T.nilable(Integer), default: nil
      const :platform_daily_micros, T.nilable(Integer), default: nil

      extend T::Sig

      sig { returns(T::Boolean) }
      def team?
        !team_daily_micros.nil? || !team_monthly_micros.nil?
      end
    end

    class QuotaDecision < T::Struct
      include Contracts::Serializable

      const :ok, T::Boolean
      const :reason, String, default: ""
      const :usage, QuotaUsage, default: QuotaUsage.new
    end

    # A position in a scan of runs: (started_at, run_id) or (finished_at, run_id).
    RunKey = T.type_alias { [String, String] }

    # What `Ledger#close_orphaned_run` did: whether this caller closed the run (false when it
    # was no longer in the status it was judged in), whether a quota reservation was settled
    # with it, and whether the run's trigger-event receipt was released.
    class OrphanClose < T::Struct
      include Contracts::Serializable

      const :closed, T::Boolean
      const :settled, T::Boolean, default: false
      const :released, T::Boolean, default: false
    end

    # The ledger's answer to `admit_run` (design §7.3 step 4, §8.8a). `duplicate` means the
    # run's trigger event already started `owner_run_id` inside the dedupe window.
    class Admission < T::Struct
      include Contracts::Serializable

      ADMITTED = "admitted"
      FULL = "full"
      DUPLICATE = "duplicate"

      const :status, String
      const :owner_run_id, T.nilable(String), default: nil
    end

    # The ledger's answer to `redeliver` (design §7.3 step 4, §8.8a): what a trigger event
    # whose id already holds a receipt should do. `none`: no live receipt, admit it as new.
    # `duplicate`: the receipt is consumed (Temporal confirmed the owner's workflow) or the
    # owner run has moved past `pending`, so nothing starts. `restart`: the owner run is
    # still `pending` and its start was never confirmed; this caller now holds the restart
    # lease and must re-issue the start for `owner_run_id`. `busy`: another start of the
    # owner run (the first delivery's, or another restart) began inside the lease.
    class Redelivery < T::Struct
      include Contracts::Serializable

      NONE = "none"
      DUPLICATE = "duplicate"
      RESTART = "restart"
      BUSY = "busy"

      const :status, String
      const :owner_run_id, T.nilable(String), default: nil
    end

    # A database poller's durable position (design §7.4), keyed by its schedule id. `version`
    # is the compare-and-set token; `last_fired_at` is the `condition` mode cooldown mark.
    class CursorRecord < T::Struct
      include Contracts::Serializable

      const :key, String
      const :value, T.nilable(String), default: nil
      const :version, Integer, default: 0
      const :last_fired_at, T.nilable(String), default: nil
      const :updated_at, String
    end
  end
end

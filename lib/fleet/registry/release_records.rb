# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/schema/units"

module Fleet
  module Registry
    # How a new version of an agent goes live (design §6 "Rollout"): agent.yaml
    # `metadata.rollout` picks the strategy and `metadata.canary` tunes a canary. `replace`
    # makes the new version active for every new run at once. `canary` sends `percent` of
    # triggers to it and, while `auto` holds, the control plane promotes it after
    # `duration_seconds` and at least `min_runs` finished canary runs, or rolls it back as
    # soon as it does measurably worse than the stable version (Rollout::Criteria).
    # Rates and margins are whole percentage points; every comparison is integer math.
    class RolloutSpec < T::Struct
      extend T::Sig
      include Contracts::Serializable

      REPLACE = "replace"
      CANARY = "canary"

      const :strategy, String, default: REPLACE
      const :percent, Integer, default: 10
      const :duration_seconds, Integer, default: 3600
      const :min_runs, Integer, default: 10
      const :max_failure_rate_increase_pct, Integer, default: 5
      const :max_cost_increase_pct, Integer, default: 25
      const :max_denial_rate_increase_pct, Integer, default: 10
      const :require_eval, T::Boolean, default: false
      const :auto, T::Boolean, default: true

      # Keys of `metadata.canary` and the props they set (the duration is parsed).
      CANARY_KEYS = %w[percent min_runs max_failure_rate_increase_pct max_cost_increase_pct
                       max_denial_rate_increase_pct require_eval auto].freeze

      # The spec an agent.yaml `metadata` block declares; `metadata.canary` is ignored for
      # `replace`. The block has passed schema validation.
      sig { params(metadata: T::Hash[String, T.untyped]).returns(RolloutSpec) }
      def self.from_metadata(metadata)
        strategy = (metadata["rollout"] || REPLACE).to_s
        return new(strategy: strategy) unless strategy == CANARY

        canary = metadata["canary"] || {}
        fields = canary.slice(*CANARY_KEYS)
        duration = canary["duration"]
        fields["duration_seconds"] = Schema::Units.duration_seconds(duration) unless duration.nil?
        from_hash(fields.merge("strategy" => strategy))
      end

      sig { returns(T::Boolean) }
      def canary?
        strategy == CANARY
      end
    end

    # One canary rollout of an agent: the `stable` version keeps `100 - percent` of
    # triggers while `candidate` takes the rest, until a promotion or rollback decides it.
    # At most one rollout per agent is `active` (a partial unique index on Postgres); a new
    # deploy or a pin supersedes it.
    class RolloutRecord < T::Struct
      include Contracts::Serializable

      ACTIVE = "active"
      PROMOTED = "promoted"
      ROLLED_BACK = "rolled_back"
      SUPERSEDED = "superseded"
      STATUSES = T.let([ACTIVE, PROMOTED, ROLLED_BACK, SUPERSEDED].freeze, T::Array[String])

      const :id, String
      const :agent, Contracts::AgentRef
      const :stable_bundle_hash, String
      const :candidate_bundle_hash, String
      const :spec, RolloutSpec
      const :status, String, default: ACTIVE
      const :started_at, String
      const :decided_at, T.nilable(String), default: nil
      const :actor, T.nilable(String), default: nil # who decided: "platform" or a user
      const :reason, String, default: ""
    end

    # What one version's runs did since a point in time: the measures a canary is judged
    # on. `finished` counts terminal runs other than canceled ones (a human stopping a run
    # says nothing about the version); `failed` the failed and budget-exhausted among them.
    # `approvals` counts approval requests of those runs and `denials` the denied ones.
    class VersionStats < T::Struct
      include Contracts::Serializable

      const :bundle_hash, String
      const :finished, Integer, default: 0
      const :succeeded, Integer, default: 0
      const :failed, Integer, default: 0
      const :running, Integer, default: 0
      const :spend_usd_micros, Integer, default: 0
      const :approvals, Integer, default: 0
      const :denials, Integer, default: 0
    end

    # One case of one replay eval (design §15 "Replay evals"): a recorded run replayed
    # against a candidate bundle and scored. `passed` is the case's deterministic
    # assertions; `score_bps` the judge's rubric score in basis points (nil without a
    # rubric). `baseline` holds the recorded run's measures, as `fleet record` wrote them.
    class EvalResultRecord < T::Struct
      include Contracts::Serializable

      const :eval_id, String
      const :agent, Contracts::AgentRef
      const :bundle_hash, String
      const :case_name, String
      const :mode, String # replay | live
      const :run_id, T.nilable(String), default: nil
      const :source_run_id, T.nilable(String), default: nil
      const :passed, T::Boolean
      const :score_bps, T.nilable(Integer), default: nil
      const :status, T.nilable(String), default: nil
      const :turns, Integer, default: 0
      const :tool_calls, Integer, default: 0
      const :cost_usd_micros, Integer, default: 0
      const :baseline, T::Hash[String, T.untyped], default: {}
      const :failures, T::Array[String], default: []
      const :judge, T::Array[T::Hash[String, T.untyped]], default: []
      const :created_at, String
    end
  end
end

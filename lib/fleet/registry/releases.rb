# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/registry/records"
require "fleet/registry/release_records"

module Fleet
  module Registry
    # The release side of the registry (design §6 "Rollout", §15 "Replay evals"): which
    # version of an agent new runs get, canary rollouts and their decisions, the per-version
    # measures a canary is judged on, and replay-eval results. `MemoryReleases` backs tests
    # and local runs; the ActiveRecord one takes the agent's `rollout:<team>/<name>` row lock
    # around every state change, so a deploy, a pin and two deciders racing each other on
    # Postgres serialize, and a decision is a conditional write that only one caller wins.
    class Releases
      extend T::Sig
      extend T::Helpers

      abstract!

      # Run statuses a canary is judged on (see VersionStats).
      FINISHED = T.let([Contracts::RunStatus::SUCCEEDED, Contracts::RunStatus::FAILED,
                        Contracts::RunStatus::BUDGET_EXHAUSTED].freeze, T::Array[String])
      FAILED = T.let([Contracts::RunStatus::FAILED, Contracts::RunStatus::BUDGET_EXHAUSTED].freeze, T::Array[String])
      OPEN = T.let([Contracts::RunStatus::PENDING, Contracts::RunStatus::RUNNING, Contracts::RunStatus::WAITING_HUMAN,
                    Contracts::RunStatus::WAITING_APPROVAL].freeze, T::Array[String])

      # Registers a built version the way `spec` says, in one step under the agent's lock.
      # `replace` (or a canary with no other active version to compare against) makes it
      # the active version and supersedes any active rollout. `canary` registers it
      # inactive and starts rollout `rollout_id` from the current active version, which
      # supersedes an earlier rollout. Returns the rollout started, if any. Re-deploying the
      # active version, or the candidate of the active rollout, changes nothing.
      sig do
        abstract.params(record: AgentVersionRecord, spec: RolloutSpec, rollout_id: String, now: String)
                .returns(T.nilable(RolloutRecord))
      end
      def deploy(record, spec:, rollout_id:, now:); end

      sig { abstract.params(agent: Contracts::AgentRef).returns(T.nilable(RolloutRecord)) }
      def active_rollout(agent); end

      sig { abstract.returns(T::Array[RolloutRecord]) }
      def active_rollouts; end

      # Every rollout of the agent, newest first.
      sig { abstract.params(agent: Contracts::AgentRef).returns(T::Array[RolloutRecord]) }
      def rollouts(agent); end

      # Decides an active rollout: `PROMOTED` makes the candidate the active version,
      # `ROLLED_BACK` leaves the stable one active. True when this call decided it; false
      # when the rollout is unknown or was already decided or superseded.
      sig do
        abstract.params(rollout_id: String, status: String, actor: String, reason: String, now: String)
                .returns(T::Boolean)
      end
      def decide_rollout(rollout_id, status:, actor:, reason:, now:); end

      # Break-glass (design §6 `fleet agent pin`): makes a registered version the active one
      # and supersedes any active rollout. False when no such version is registered.
      sig do
        abstract.params(agent: Contracts::AgentRef, bundle_hash: String, actor: String, now: String)
                .returns(T::Boolean)
      end
      def pin(agent, bundle_hash, actor:, now:); end

      # What the agent's root runs on `bundle_hash` started at or after `since` did.
      sig { abstract.params(agent: Contracts::AgentRef, bundle_hash: String, since: String).returns(VersionStats) }
      def version_stats(agent, bundle_hash, since:); end

      # Idempotent on (eval_id, case_name).
      sig { abstract.params(record: EvalResultRecord).void }
      def record_eval_result(record); end

      # Every eval result recorded for the bundle, oldest first.
      sig { abstract.params(agent: Contracts::AgentRef, bundle_hash: String).returns(T::Array[EvalResultRecord]) }
      def eval_results(agent, bundle_hash:); end

      sig { abstract.params(event_id: String).returns(T.nilable(TriggerEventRecord)) }
      def trigger_event(event_id); end

      # The run's own cost rows (not its subagents'), by turn: what `fleet record` replays
      # as each scripted response's usage.
      sig { abstract.params(run_id: String).returns(T::Array[CostRecord]) }
      def costs_for_run(run_id); end

      # The promotion gate for `require_eval`: the bundle's most recent eval has at least
      # one case and every case passed.
      sig { params(agent: Contracts::AgentRef, bundle_hash: String).returns(T::Boolean) }
      def eval_passed?(agent, bundle_hash)
        results = eval_results(agent, bundle_hash: bundle_hash)
        latest = results.last
        return false if latest.nil?

        results.select { |r| r.eval_id == latest.eval_id }.all?(&:passed)
      end

      # What `deploy` does, given the agent's active version and active rollout: nothing
      # (`:keep`, the version is already the rollout's candidate), start a canary
      # (`:canary`), or make the version active (`:replace`). Both of the latter supersede
      # the active rollout.
      sig do
        params(record: AgentVersionRecord, spec: RolloutSpec, active_hash: T.nilable(String),
               rollout: T.nilable(RolloutRecord)).returns(Symbol)
      end
      def self.deploy_action(record, spec, active_hash, rollout)
        return :keep if rollout && rollout.candidate_bundle_hash == record.bundle_hash
        return :canary if spec.canary? && active_hash && active_hash != record.bundle_hash

        :replace
      end

      # The rollout `deploy` starts for a canary.
      sig do
        params(id: String, record: AgentVersionRecord, spec: RolloutSpec, stable: String, now: String)
          .returns(RolloutRecord)
      end
      def self.new_rollout(id, record, spec, stable, now)
        RolloutRecord.new(id: id, agent: Contracts::AgentRef.new(team: record.team, name: record.name),
                          stable_bundle_hash: stable, candidate_bundle_hash: record.bundle_hash, spec: spec,
                          started_at: now)
      end

      # Tallies root runs and the approvals of the finished ones into a VersionStats.
      sig do
        params(bundle_hash: String, runs: T::Array[RunRecord], approvals: T::Array[ApprovalRecord])
          .returns(VersionStats)
      end
      def self.tally(bundle_hash, runs, approvals)
        finished = runs.select { |r| FINISHED.include?(r.status) }
        ids = finished.to_h { |r| [r.run_id, true] }
        approvals = approvals.select { |a| ids.key?(a.request.run_id) }
        VersionStats.new(
          bundle_hash: bundle_hash, finished: finished.size,
          succeeded: finished.count { |r| r.status == Contracts::RunStatus::SUCCEEDED },
          failed: finished.count { |r| FAILED.include?(r.status) },
          running: runs.count { |r| OPEN.include?(r.status) },
          spend_usd_micros: finished.sum(&:spend_usd_micros),
          approvals: approvals.size, denials: approvals.count { |a| a.decision&.approved == false }
        )
      end
    end
  end
end

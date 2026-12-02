# typed: strict
# frozen_string_literal: true

require "monitor"
require "fleet/registry/releases"

module Fleet
  module Registry
    # Monitor-guarded releases for `MemoryStore`: the same semantics as the database
    # implementation's row lock, for local runs and tests only.
    class MemoryReleases < Releases
      extend T::Sig

      sig { params(store: Store).void }
      def initialize(store:)
        super()
        @store = store
        @monitor = T.let(Monitor.new, Monitor)
        @rollouts = T.let([], T::Array[RolloutRecord])
        @evals = T.let([], T::Array[EvalResultRecord])
      end

      sig do
        override.params(record: AgentVersionRecord, spec: RolloutSpec, rollout_id: String, now: String)
                .returns(T.nilable(RolloutRecord))
      end
      def deploy(record, spec:, rollout_id:, now:)
        agent = Contracts::AgentRef.new(team: record.team, name: record.name)
        @monitor.synchronize do
          rollout = active_rollout(agent)
          active = @store.find_agent_version(agent)
          case Releases.deploy_action(record, spec, active&.bundle_hash, rollout)
          when :keep then rollout
          when :canary
            supersede(rollout, now)
            @store.register_agent_version(with_active(record, false))
            started = Releases.new_rollout(rollout_id, record, spec, T.must(active).bundle_hash, now)
            @rollouts << started
            started
          else
            supersede(rollout, now)
            @store.register_agent_version(with_active(record, true))
            nil
          end
        end
      end

      sig { override.params(agent: Contracts::AgentRef).returns(T.nilable(RolloutRecord)) }
      def active_rollout(agent)
        @monitor.synchronize { active_rollouts.find { |r| r.agent.to_s == agent.to_s } }
      end

      sig { override.returns(T::Array[RolloutRecord]) }
      def active_rollouts
        @monitor.synchronize { @rollouts.select { |r| r.status == RolloutRecord::ACTIVE } }
      end

      sig { override.params(agent: Contracts::AgentRef).returns(T::Array[RolloutRecord]) }
      def rollouts(agent)
        @monitor.synchronize { @rollouts.select { |r| r.agent.to_s == agent.to_s }.reverse }
      end

      sig do
        override.params(rollout_id: String, status: String, actor: String, reason: String, now: String)
                .returns(T::Boolean)
      end
      def decide_rollout(rollout_id, status:, actor:, reason:, now:)
        @monitor.synchronize do
          rollout = @rollouts.find { |r| r.id == rollout_id && r.status == RolloutRecord::ACTIVE }
          next false if rollout.nil?

          if status == RolloutRecord::PROMOTED
            candidate = @store.find_agent_version(rollout.agent, bundle_hash: rollout.candidate_bundle_hash)
            @store.register_agent_version(with_active(T.must(candidate), true))
          end
          replace(rollout, status: status, actor: actor, reason: reason, now: now)
          true
        end
      end

      sig do
        override.params(agent: Contracts::AgentRef, bundle_hash: String, actor: String, now: String)
                .returns(T::Boolean)
      end
      def pin(agent, bundle_hash, actor:, now:)
        @monitor.synchronize do
          version = @store.find_agent_version(agent, bundle_hash: bundle_hash)
          next false if version.nil?

          rollout = active_rollout(agent)
          if rollout
            replace(rollout, status: RolloutRecord::SUPERSEDED, actor: actor, reason: "pinned #{bundle_hash}",
                             now: now)
          end
          @store.register_agent_version(with_active(version, true))
          true
        end
      end

      sig do
        override.params(agent: Contracts::AgentRef, bundle_hash: String, since: String).returns(VersionStats)
      end
      def version_stats(agent, bundle_hash, since:)
        runs = @store.runs_for_agent(agent).select do |r|
          r.bundle_hash == bundle_hash && r.started_at >= since && r.lineage.root_run_id == r.run_id
        end
        Releases.tally(bundle_hash, runs, runs.flat_map { |r| @store.approvals_for_run(r.run_id) })
      end

      sig { override.params(record: EvalResultRecord).void }
      def record_eval_result(record)
        @monitor.synchronize do
          @evals.reject! { |e| e.eval_id == record.eval_id && e.case_name == record.case_name }
          @evals << record
        end
      end

      sig do
        override.params(agent: Contracts::AgentRef, bundle_hash: String).returns(T::Array[EvalResultRecord])
      end
      def eval_results(agent, bundle_hash:)
        @monitor.synchronize { @evals.select { |e| e.agent.to_s == agent.to_s && e.bundle_hash == bundle_hash } }
      end

      sig { override.params(event_id: String).returns(T.nilable(TriggerEventRecord)) }
      def trigger_event(event_id)
        T.unsafe(@store).trigger_events.find { |t| t.event.id == event_id }
      end

      sig { override.params(run_id: String).returns(T::Array[CostRecord]) }
      def costs_for_run(run_id)
        T.unsafe(@store).costs_for_run(run_id)
      end

      private

      sig { params(record: AgentVersionRecord, active: T::Boolean).returns(AgentVersionRecord) }
      def with_active(record, active)
        AgentVersionRecord.from_hash(record.to_h.merge("active" => active))
      end

      sig { params(rollout: T.nilable(RolloutRecord), now: String).void }
      def supersede(rollout, now)
        return if rollout.nil?

        replace(rollout, status: RolloutRecord::SUPERSEDED, actor: "platform", reason: "superseded by a new deploy",
                         now: now)
      end

      sig { params(rollout: RolloutRecord, status: String, actor: String, reason: String, now: String).void }
      def replace(rollout, status:, actor:, reason:, now:)
        decided = RolloutRecord.from_hash(rollout.to_h.merge("status" => status, "actor" => actor,
                                                             "reason" => reason, "decided_at" => now))
        @rollouts.map! { |r| r.id == rollout.id ? decided : r }
      end
    end
  end
end

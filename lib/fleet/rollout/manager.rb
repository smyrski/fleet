# typed: strict
# frozen_string_literal: true

require "securerandom"
require "time"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/rollout/criteria"

module Fleet
  module Rollout
    # Deploys versions and decides canaries (design §6): the one place the controller, the
    # control worker's sweep, the gateway API, the web UI and the CLI change which version
    # of an agent is live. Every change is recorded as an audit event (no run id) naming who
    # made it.
    class Manager
      extend T::Sig

      class Error < StandardError; end

      PLATFORM = "platform"

      Clock = T.type_alias { T.proc.returns(String) }
      CLOCK = T.let(-> { Time.now.utc.iso8601 }, Clock)

      # What one rollout looks like now: both versions' measures and what the automatic
      # criteria would do.
      class Status < T::Struct
        include Contracts::Serializable

        const :rollout, Registry::RolloutRecord
        const :stable, Registry::VersionStats
        const :candidate, Registry::VersionStats
        const :eval_passed, T::Boolean
        const :decision, String
        const :reason, String
      end

      sig { params(store: Registry::Store, clock: Clock).void }
      def initialize(store:, clock: CLOCK)
        @store = store
        @clock = clock
      end

      # Registers a built version under its rollout spec (Releases#deploy). Returns the
      # canary started, if any.
      sig do
        params(record: Registry::AgentVersionRecord, spec: Registry::RolloutSpec, actor: String)
          .returns(T.nilable(Registry::RolloutRecord))
      end
      def deploy(record, spec, actor: PLATFORM)
        now = @clock.call
        id = "ro_#{SecureRandom.hex(8)}"
        rollout = @store.releases.deploy(record, spec: spec, rollout_id: id, now: now)
        if rollout && rollout.id == id
          audit("rollout_started", actor, rollout.agent, now, rollout_detail(rollout))
        else
          audit("version_deployed", actor, Contracts::AgentRef.new(team: record.team, name: record.name), now,
                { "bundle_hash" => record.bundle_hash, "strategy" => spec.strategy,
                  "rollout_id" => rollout&.id }.compact)
        end
        rollout
      end

      sig { params(rollout: Registry::RolloutRecord).returns(Status) }
      def status(rollout)
        releases = @store.releases
        stable = releases.version_stats(rollout.agent, rollout.stable_bundle_hash, since: rollout.started_at)
        candidate = releases.version_stats(rollout.agent, rollout.candidate_bundle_hash, since: rollout.started_at)
        passed = releases.eval_passed?(rollout.agent, rollout.candidate_bundle_hash)
        decision = Criteria.decide(rollout.spec, stable, candidate, elapsed_ms: elapsed_ms(rollout.started_at),
                                                                    eval_passed: passed)
        Status.new(rollout: rollout, stable: stable, candidate: candidate, eval_passed: passed,
                   decision: decision.action, reason: decision.reason)
      end

      # Applies the automatic decision to every active rollout with `auto` on. Returns the
      # statuses of the rollouts this call decided.
      sig { returns(T::Array[Status]) }
      def sweep
        @store.releases.active_rollouts.select { |r| r.spec.auto }.filter_map do |rollout|
          current = status(rollout)
          next nil if current.decision == Criteria::HOLD

          status = current.decision == Criteria::PROMOTE ? Registry::RolloutRecord::PROMOTED : Registry::RolloutRecord::ROLLED_BACK
          current if decide(rollout, status, PLATFORM, current.reason, current)
        end
      end

      # Manual promotion of the agent's active canary; raises Error without one.
      sig { params(agent: Contracts::AgentRef, actor: String, reason: String).returns(Registry::RolloutRecord) }
      def promote(agent, actor:, reason: "")
        manual(agent, Registry::RolloutRecord::PROMOTED, actor, reason)
      end

      # Manual rollback of the agent's active canary; raises Error without one.
      sig { params(agent: Contracts::AgentRef, actor: String, reason: String).returns(Registry::RolloutRecord) }
      def rollback(agent, actor:, reason: "")
        manual(agent, Registry::RolloutRecord::ROLLED_BACK, actor, reason)
      end

      # Break-glass pin (design §6 `fleet agent pin`): raises Error for an unknown version.
      sig { params(agent: Contracts::AgentRef, bundle_hash: String, actor: String).void }
      def pin(agent, bundle_hash, actor:)
        now = @clock.call
        raise Error, "agent #{agent} has no version #{bundle_hash}" unless @store.releases.pin(agent, bundle_hash,
                                                                                               actor: actor, now: now)

        audit("version_pinned", actor, agent, now, { "bundle_hash" => bundle_hash })
      end

      private

      sig do
        params(agent: Contracts::AgentRef, status: String, actor: String, reason: String)
          .returns(Registry::RolloutRecord)
      end
      def manual(agent, status, actor, reason)
        rollout = @store.releases.active_rollout(agent) or raise Error, "agent #{agent} has no active canary"
        kind = status == Registry::RolloutRecord::PROMOTED ? "promotion" : "rollback"
        text = reason.empty? ? "manual #{kind}" : reason
        raise Error, "rollout #{rollout.id} was decided concurrently" unless decide(rollout, status, actor, text,
                                                                                    status(rollout))

        T.must(@store.releases.rollouts(agent).find { |r| r.id == rollout.id })
      end

      sig do
        params(rollout: Registry::RolloutRecord, status: String, actor: String, reason: String, current: Status)
          .returns(T::Boolean)
      end
      def decide(rollout, status, actor, reason, current) # rubocop:disable Naming/PredicateMethod -- a write that reports whether it won
        now = @clock.call
        return false unless @store.releases.decide_rollout(rollout.id, status: status, actor: actor, reason: reason,
                                                                       now: now)

        kind = status == Registry::RolloutRecord::PROMOTED ? "rollout_promoted" : "rollout_rolled_back"
        audit(kind, actor, rollout.agent, now, rollout_detail(rollout).merge(
                                                 "reason" => reason, "stable_stats" => current.stable.to_h,
                                                 "candidate_stats" => current.candidate.to_h
                                               ))
        true
      end

      sig { params(rollout: Registry::RolloutRecord).returns(T::Hash[String, T.untyped]) }
      def rollout_detail(rollout)
        { "agent" => rollout.agent.to_s, "rollout_id" => rollout.id, "stable" => rollout.stable_bundle_hash,
          "candidate" => rollout.candidate_bundle_hash, "percent" => rollout.spec.percent }
      end

      sig do
        params(kind: String, actor: String, agent: Contracts::AgentRef, now: String,
               detail: T::Hash[String, T.untyped]).void
      end
      def audit(kind, actor, agent, now, detail)
        @store.record_audit(Registry::AuditEvent.new(kind: kind, actor: actor,
                                                     detail: { "agent" => agent.to_s }.merge(detail),
                                                     created_at: now))
      end

      sig { params(started_at: String).returns(Integer) }
      def elapsed_ms(started_at)
        (Time.iso8601(@clock.call).to_i - Time.iso8601(started_at).to_i) * 1000
      end
    end
  end
end

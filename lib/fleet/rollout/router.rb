# typed: strict
# frozen_string_literal: true

require "digest"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"

module Fleet
  module Rollout
    # Which version a trigger runs during a canary (design §6 "Rollout"). The split is a
    # pure function of the rollout id and the event's dedupe key, so a retried or re-sent
    # event, and every event of one alert, lands on the same version, and nothing about it
    # lives in process memory: any gateway replica computes the same answer.
    module Router
      extend T::Sig

      BUCKETS = 10_000 # basis points

      # 0...BUCKETS: the first eight hex digits of SHA-256("<rollout id>:<dedupe key>")
      # modulo BUCKETS. Salting with the rollout id gives each canary its own sample.
      sig { params(rollout_id: String, dedupe_key: String).returns(Integer) }
      def self.bucket(rollout_id, dedupe_key)
        Integer(Digest::SHA256.hexdigest("#{rollout_id}:#{dedupe_key}")[0, 8].to_s, 16) % BUCKETS
      end

      # True when the event belongs to the candidate: its bucket is below `percent` of them.
      sig { params(rollout: Registry::RolloutRecord, dedupe_key: String).returns(T::Boolean) }
      def self.candidate?(rollout, dedupe_key)
        bucket(rollout.id, dedupe_key) < rollout.spec.percent * (BUCKETS / 100)
      end
    end

    # The version one trigger runs and, during a canary, which arm it was routed to.
    class Selection < T::Struct
      extend T::Sig

      STABLE = "stable"
      CANDIDATE = "candidate"

      const :version, Registry::AgentVersionRecord
      const :rollout_id, T.nilable(String), default: nil
      const :arm, T.nilable(String), default: nil

      # Recorded with the trigger's audit event.
      sig { returns(T::Hash[String, String]) }
      def audit_detail
        id = rollout_id
        id.nil? ? {} : { "rollout_id" => id, "rollout_arm" => arm.to_s }
      end
    end

    # Picks the version for a trigger: the active one, or during a canary the arm the
    # Router assigns. Reads the active rollout once; its two bundle hashes name the
    # versions, so a promotion committing concurrently cannot produce a mix of the two.
    class Selector
      extend T::Sig

      sig { params(store: Registry::Store).void }
      def initialize(store)
        @store = store
      end

      # Nil when the agent has no active version.
      sig { params(agent: Contracts::AgentRef, dedupe_key: String).returns(T.nilable(Selection)) }
      def select(agent, dedupe_key)
        rollout = @store.releases.active_rollout(agent)
        return active(agent) if rollout.nil?

        candidate = Router.candidate?(rollout, dedupe_key)
        hash = candidate ? rollout.candidate_bundle_hash : rollout.stable_bundle_hash
        version = @store.find_agent_version(agent, bundle_hash: hash)
        return active(agent) if version.nil?

        Selection.new(version: version, rollout_id: rollout.id,
                      arm: candidate ? Selection::CANDIDATE : Selection::STABLE)
      end

      private

      sig { params(agent: Contracts::AgentRef).returns(T.nilable(Selection)) }
      def active(agent)
        version = @store.find_agent_version(agent)
        version && Selection.new(version: version)
      end
    end
  end
end

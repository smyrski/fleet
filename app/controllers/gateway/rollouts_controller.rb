# typed: strict
# frozen_string_literal: true

module Gateway
  # The rollout API (design §6 "Rollout"), behind the `api` bearer secret: read an agent's
  # active version and canary, promote or roll back the canary by hand, and pin a version
  # (break-glass). `fleet agent` and the web UI drive the same Rollout::Manager.
  class RolloutsController < BaseController
    extend T::Sig

    HISTORY = 10

    # GET /api/agents/:team/:agent/rollout
    sig { void }
    def show
      authenticate!("api", methods: [:bearer])
      agent = agent_ref
      active = runtime.store.find_agent_version(agent) or
        raise Fleet::Gateway::HttpError.new(404, "agent #{agent} has no active version")
      releases = runtime.store.releases
      history = releases.rollouts(agent)
      rollout = releases.active_rollout(agent)
      render json: { "agent" => agent.to_s, "active_bundle_hash" => active.bundle_hash,
                     "rollout" => rollout && manager.status(rollout).to_h,
                     "history" => history.first(HISTORY).map(&:to_h) }
    end

    # POST /api/agents/:team/:agent/rollout/promote — {actor?, reason?}
    sig { void }
    def promote
      decide { |agent, actor, reason| manager.promote(agent, actor: actor, reason: reason) }
    end

    # POST /api/agents/:team/:agent/rollout/rollback — {actor?, reason?}
    sig { void }
    def rollback
      decide { |agent, actor, reason| manager.rollback(agent, actor: actor, reason: reason) }
    end

    # POST /api/agents/:team/:agent/pin — {bundle_hash, actor?}
    sig { void }
    def pin
      body = parse_object(authenticate!("api", methods: [:bearer]))
      hash = body["bundle_hash"]
      raise Fleet::Gateway::HttpError.new(400, "bundle_hash is required") unless hash.is_a?(String) && !hash.empty?

      manager.pin(agent_ref, hash, actor: actor(body))
      render json: { "agent" => agent_ref.to_s, "active_bundle_hash" => hash }
    rescue Fleet::Rollout::Manager::Error => e
      raise Fleet::Gateway::HttpError.new(404, e.message)
    end

    private

    sig do
      params(blk: T.proc.params(agent: Fleet::Contracts::AgentRef, actor: String, reason: String)
                   .returns(Fleet::Registry::RolloutRecord)).void
    end
    def decide(&blk)
      body = parse_object(authenticate!("api", methods: [:bearer]))
      reason = body["reason"].is_a?(String) ? body["reason"] : ""
      rollout = blk.call(agent_ref, actor(body), reason)
      render json: { "rollout" => rollout.to_h,
                     "active_bundle_hash" => T.must(runtime.store.find_agent_version(agent_ref)).bundle_hash }
    rescue Fleet::Rollout::Manager::Error => e
      raise Fleet::Gateway::HttpError.new(409, e.message)
    end

    # Who made the change, as the caller states it ("api" when it does not).
    sig { params(body: T::Hash[String, T.untyped]).returns(String) }
    def actor(body)
      value = body["actor"]
      value.is_a?(String) && !value.strip.empty? ? "api:#{value.strip}" : "api"
    end

    sig { returns(Fleet::Rollout::Manager) }
    def manager
      Fleet::Rollout::Manager.new(store: runtime.store)
    end
  end
end

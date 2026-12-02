# typed: strict
# frozen_string_literal: true

require "time"
require "yaml"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/rollout"
require "fleet/controller/catalog"
require "fleet/controller/bundle"

module Fleet
  module Controller
    # Builds an agent directory into a bundle and registers it the way the controller does
    # on merge (design §6): the active version, or a canary of the active one when its
    # `agent.yaml` says `metadata.rollout: canary` (Rollout::Manager#deploy). The catalog is
    # the platform built-ins plus the agents repo's `tools/`, found by walking up from the
    # directory. Used by the end-to-end harness and by `bin/dev`.
    class Deployer
      extend T::Sig

      sig { params(store: Registry::Store, out_dir: String, actor: String).void }
      def initialize(store:, out_dir:, actor: Rollout::Manager::PLATFORM)
        @store = store
        @out_dir = out_dir
        @actor = actor
      end

      # Returns the registered version.
      sig { params(agent_dir: String).returns(Registry::AgentVersionRecord) }
      def deploy(agent_dir)
        path = File.expand_path(agent_dir)
        catalog = Catalog.load(Catalog.detect_root(path))
        result = Bundle.build(path, catalog, out_dir: @out_dir)
        plan = Contracts::RunPlan.from_hash(result.manifest.fetch("plan"))
        triggers = YAML.safe_load_file(File.join(path, "agent.yaml")).dig("spec", "triggers") || []
        record = Registry::AgentVersionRecord.new(
          team: plan.agent.team, name: plan.agent.name, bundle_hash: result.bundle_hash,
          bundle_uri: "file://#{result.bundle_path}", plan: plan, triggers: triggers, created_at: Time.now.utc.iso8601
        )
        spec = Registry::RolloutSpec.from_hash(result.manifest.fetch("rollout"))
        Rollout::Manager.new(store: @store).deploy(record, spec, actor: @actor)
        record
      end
    end
  end
end

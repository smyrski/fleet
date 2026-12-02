# typed: strict
# frozen_string_literal: true

require "json"
require "temporalio/activity"
require "fleet/contracts"
require "fleet/registry"
require "fleet/rollout/router"
require "fleet/brain/activities"
require "fleet/workflows/activity_catalog"
require "fleet/workflows/payloads"
require "fleet/workflows/subagent_payloads"
require "fleet/workflows/subagent_plan"

module Fleet
  module Brain
    module Activities
      # subagent.prepare (design §12): the child run a parent's checked spawn_subagent call
      # starts. Resolves the named agent's version the way the gateway does for a trigger:
      # the active one, or during a canary the arm Rollout::Router assigns to the parent's
      # trigger (its dedupe key), so a tree's children of one agent share an arm and the
      # canary's sample covers delegated work too. Checks that the spawn binding
      # names an allowed spawn_subagent call of the parent, derives the child's plan
      # (SubagentPlan) and creates its pending run row with its lineage and workflow id.
      # Idempotent on the child run id: a retry finds the row and audits nothing twice.
      class SubagentPrepare < Base
        activity_name Workflows::ActivityCatalog::SUBAGENT_PREPARE

        SPAWN_TOOL = "spawn_subagent"
        ALLOW = "allow"

        sig { params(registry: Registry::Store, clock: Clock, bundle_root: T.nilable(String)).void }
        def initialize(registry:, clock: DEFAULT_CLOCK, bundle_root: nil)
          super(registry: registry, clock: clock)
          @bundle_root = T.let(bundle_root || ENV.fetch("FLEET_BUNDLE_ROOT", "bundles"), String)
        end

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::SubagentPrepareInput.from_hash(payload)
          selection = Rollout::Selector.new(@registry).select(input.agent, input.parent.trigger.dedupe_key)
          raise non_retryable("subagent #{input.agent} has no deployed version") if selection.nil?

          check_binding!(input)
          run_input = child_input(input, selection.version)
          workflow_id = "subagent:#{input.child_run_id}"
          create_run(input, selection, run_input, workflow_id)
          stream(input.parent.run_id, [Registry::NewStreamEvent.new(
            kind: Registry::StreamKind::SUBAGENT_STARTED, dedupe_key: "subagent:#{input.child_run_id}",
            payload: { "run_id" => input.child_run_id, "agent" => input.agent.to_s, "task" => input.task[0, 500],
                       "spawn_binding" => input.spawn_binding }
          )])
          Payloads::SubagentPrepareOutput.new(run_input: run_input, workflow_id: workflow_id).to_h
        end

        private

        # The binding is the idempotency key of the parent's spawn_subagent call, recorded
        # with the decision OpenAPPA gave it (design §9.6): a child starts only for a spawn
        # the parent's runtime allowed.
        sig { params(input: Payloads::SubagentPrepareInput).void }
        def check_binding!(input)
          record = @registry.find_tool_call(input.spawn_binding)
          return if record && record.run_id == input.parent.run_id && record.call.name == SPAWN_TOOL &&
                    record.decision&.action == ALLOW

          raise non_retryable("spawn binding #{input.spawn_binding} does not name an allowed spawn_subagent call " \
                              "of run #{input.parent.run_id}")
        end

        sig do
          params(input: Payloads::SubagentPrepareInput, version: Registry::AgentVersionRecord)
            .returns(Contracts::RunInput)
        end
        def child_input(input, version)
          parent = input.parent
          plan = Workflows::SubagentPlan.derive(parent: parent.plan, child: version.plan,
                                                max_usd_micros: input.max_usd_micros,
                                                max_wallclock_seconds: input.max_wallclock_seconds)
          lineage = Contracts::Lineage.new(root_run_id: parent.lineage.root_run_id, parent_run_id: parent.run_id,
                                           depth: parent.lineage.depth + 1, spawn_binding: input.spawn_binding)
          Contracts::RunInput.new(run_id: input.child_run_id, plan: plan, trigger: parent.trigger, lineage: lineage,
                                  task: task(input), bundle_uri: bundle_uri(version.bundle_uri),
                                  quiet: !parent.plan.subagents.verbose, trust: input.trust,
                                  tainted_by: input.tainted_by)
        end

        sig { params(input: Payloads::SubagentPrepareInput).returns(String) }
        def task(input)
          return input.task if input.context.empty?

          "#{input.task}\n\nContext:\n```json\n#{JSON.pretty_generate(input.context)}\n```"
        end

        # Like the gateway's launcher: a URI with a scheme as-is, a relative path under the
        # bundle root.
        sig { params(uri: String).returns(String) }
        def bundle_uri(uri)
          return uri if uri.include?("://")

          "file://#{File.expand_path(uri, @bundle_root)}"
        end

        sig do
          params(input: Payloads::SubagentPrepareInput, selection: Rollout::Selection,
                 run_input: Contracts::RunInput, workflow_id: String).void
        end
        def create_run(input, selection, run_input, workflow_id)
          return unless @registry.get_run(input.child_run_id).nil?

          @registry.create_run(Registry::RunRecord.new(
                                 run_id: input.child_run_id, agent: input.agent,
                                 bundle_hash: selection.version.bundle_hash, trigger_id: input.parent.trigger.id,
                                 lineage: run_input.lineage,
                                 status: Contracts::RunStatus::PENDING, started_at: now, workflow_id: workflow_id,
                                 workflow_namespace: namespace
                               ))
          audit_spawn(input, run_input, selection.audit_detail)
        end

        sig do
          params(input: Payloads::SubagentPrepareInput, run_input: Contracts::RunInput,
                 rollout: T::Hash[String, String]).void
        end
        def audit_spawn(input, run_input, rollout)
          audit(input.parent.run_id, "subagent_spawned",
                { "child_run_id" => input.child_run_id, "agent" => input.agent.to_s,
                  "max_usd_micros" => run_input.plan.budget.max_usd_micros, "spawn_binding" => input.spawn_binding })
          audit(input.child_run_id, "subagent_started",
                { "parent_run_id" => input.parent.run_id, "depth" => run_input.lineage.depth,
                  "spawn_binding" => input.spawn_binding }.merge(rollout))
        end

        # The namespace the parent runs in, where the child is started too.
        sig { returns(T.nilable(String)) }
        def namespace
          return nil unless Temporalio::Activity::Context.exist?

          Temporalio::Activity::Context.current.info.workflow_namespace
        end

        sig { params(run_id: String, kind: String, detail: T::Hash[String, T.untyped]).void }
        def audit(run_id, kind, detail)
          @registry.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: kind, detail: detail, created_at: now))
        end
      end

      # subagent.collect (design §12): what a child that ended left in the registry, so a
      # canceled or failed child settles like a finished one. Its spend is the ledger's
      # (the child and its descendants), written onto its run row when that row lags.
      class SubagentCollect < Base
        activity_name Workflows::ActivityCatalog::SUBAGENT_COLLECT

        sig { params(payload: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(payload)
          input = Payloads::SubagentCollectInput.from_hash(payload)
          run = @registry.get_run(input.run_id)
          raise non_retryable("subagent run #{input.run_id} not found") if run.nil?

          spend = @registry.spend_for_run(input.run_id)
          @registry.update_run(input.run_id, { spend_usd_micros: spend }) if spend != run.spend_usd_micros
          outcome = run.outcome
          Payloads::SubagentCollectOutput.new(
            status: run.status, summary: outcome ? outcome.summary : "subagent ended #{run.status} without a summary",
            actions_taken: outcome ? outcome.actions_taken : [], spend_usd_micros: spend,
            trust: outcome&.trust, tainted_by: outcome ? outcome.tainted_by : []
          ).to_h
        end
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/registry"
require "fleet/rollout/router"
require "fleet/telemetry"
require "fleet/gateway/http_error"
require "fleet/gateway/ids"
require "fleet/gateway/launcher"
require "fleet/gateway/receipts"
require "fleet/gateway/resolve"
require "fleet/gateway/team_caps"
require "fleet/gateway/trail"
require "fleet/gateway/trigger_limits"

module Fleet
  module Gateway
    # Turns a normalized TriggerEvent into a run (design §7.3 steps 3-5, §13): resolve the
    # active agent version, reserve the run's `max_usd` in the quota ledger, admit it under
    # the per-agent `max_parallel` gate, persist the event and the audit trail, then start
    # (or signal) the workflow. Every accepted and rejected event is persisted (§16: audit).
    # Admission reads nothing process-local: the quota and the gate are decided inside the
    # registry under its locks (§8.8a).
    #
    # Every run reserves, with or without `quotas`, so the ledger holds all spend and the
    # team caps and the platform daily cap see it. The run's terminal update settles the reservation to the
    # actual spend; a run that never starts settles to zero here.
    #
    # A trigger event starts at most one run (§8.8a "trigger events are idempotent on event
    # id"): admission claims a receipt for the event id, consumed once Temporal confirmed the
    # run's workflow, so a re-sent event (a database poll tick that crashed before saving its
    # cursor) answers 200 with the run it already started, even after that run finished, and
    # one whose start was never confirmed starts that same run again (Receipts). The receipt
    # lasts `dedupe_window_ms`. Dedupe keys are a separate, weaker guarantee: one open
    # execution per key (Temporal's USE_EXISTING), so a re-fired alert, which has a fresh
    # event id, still starts a new run once the previous one closed.
    class Ingress
      extend T::Sig

      # Triggers of this priority start even when the platform daily cap is spent, and past
      # their team's caps unless the team sets `critical_bypass: false` (§13).
      CRITICAL = "critical"
      # How long an event id stays claimed by the run it started: seven days.
      DEDUPE_WINDOW_MS = T.let(7 * 24 * 3_600_000, Integer)

      MsClock = T.type_alias { T.proc.returns(Integer) }
      EPOCH_MS = T.let(-> { T.cast(Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond), Integer) }, MsClock)

      sig do
        params(store: Registry::Store, launcher: Launcher, max_parallel: Integer, logger: Log,
               clock: Ids::Clock, platform_daily_usd_micros: T.nilable(Integer), dedupe_window_ms: Integer,
               clock_ms: MsClock, team_caps: TeamCaps).void
      end
      def initialize(store:, launcher:, max_parallel:, logger:, clock: Ids::CLOCK, platform_daily_usd_micros: nil, # rubocop:disable Metrics/ParameterLists
                     dedupe_window_ms: DEDUPE_WINDOW_MS, clock_ms: EPOCH_MS, team_caps: TeamCaps.new)
        @store = store
        @launcher = launcher
        @max_parallel = max_parallel
        @logger = logger
        @clock = clock
        @platform_daily_usd_micros = platform_daily_usd_micros
        @dedupe_window_ms = dedupe_window_ms
        @clock_ms = clock_ms
        @team_caps = team_caps
        @versions = T.let(Rollout::Selector.new(store), Rollout::Selector)
        @trail = T.let(Trail.new(store), Trail)
        @receipts = T.let(Receipts.new(store: store, launcher: launcher, logger: logger, trail: @trail, clock: clock,
                                       clock_ms: clock_ms, window_ms: dedupe_window_ms), Receipts)
      end

      # The active version for an agent; 404 when none is registered.
      sig { params(agent: Contracts::AgentRef).returns(Registry::AgentVersionRecord) }
      def agent_version(agent)
        @store.find_agent_version(agent) or raise HttpError.new(404, "agent #{agent} has no active version")
      end

      # Starts a run for `event`. Returns 202 when a workflow was started, 200 when the event
      # already started a run or an execution for the same dedupe key already owned it, 503
      # when the agent's quota or `max_parallel` is exhausted. The limit is the gateway-wide
      # one, narrowed (never widened) by the `concurrency.max_parallel` of the active
      # version's triggers for the event's source; `trigger_index` picks one trigger when the
      # caller knows it (a database poller), otherwise the strictest of that source applies.
      #
      # Each accepted event is the root span of its run's trace (design §17), linked to the
      # request that delivered it.
      sig { params(event: Contracts::TriggerEvent, trigger_index: T.untyped).returns(Outcome) }
      def accept(event, trigger_index: nil)
        Telemetry.root_span("fleet.run.admit", attributes: { "fleet.agent" => event.agent.to_s,
                                                             "fleet.trigger.source" => event.source }) do |span|
          admitted(event, trigger_index).tap do |outcome|
            span.set({ "fleet.run_id" => outcome.body["run_id"], "fleet.admission.status" => outcome.status })
          end
        end
      end

      sig { params(event: Contracts::TriggerEvent, trigger_index: T.untyped).returns(Outcome) }
      def admitted(event, trigger_index)
        redelivered = @receipts.redelivered(event)
        return redelivered if redelivered

        selection = select_version(event)
        version = selection.version
        run_id = Ids.run_id
        now = @clock.call
        refused = reserve_quota(event, version, run_id, now) || admit(event, version, run_id, now, trigger_index)
        return refused if refused

        workflow_id = Launcher.workflow_id(event.agent, event.dedupe_key)
        persist_accepted(event, selection, run_id, workflow_id, now)
        result = launch(event, version, run_id)
        @receipts.settle_duplicate(event, run_id, result) unless result.started
        @receipts.consume(event, run_id)
        Outcome.new(status: result.started ? 202 : 200,
                    body: { "run_id" => result.run_id, "workflow_id" => result.workflow_id,
                            "started" => result.started, "trigger_id" => event.id })
      end

      # Delivers a follow-up event (an alert resolving) to the running workflow as
      # `trigger_update`. A missing workflow is not an error: the run already finished. Agents
      # whose triggers set `on_resolve: ignore` are never signaled.
      sig { params(event: Contracts::TriggerEvent).returns(Outcome) }
      def signal_update(event)
        version = agent_version(event.agent)
        workflow_id = Launcher.workflow_id(event.agent, event.dedupe_key)
        wanted = Resolve.signal?(version.triggers, event.source)
        delivered = wanted && @launcher.signal(workflow_id, "trigger_update", event.payload)
        reason = Resolve.reason(wanted: wanted, delivered: delivered, workflow_id: workflow_id)
        @trail.record(event, accepted: delivered, reason: reason)
        Outcome.new(status: 200, body: { "workflow_id" => workflow_id, "signaled" => delivered,
                                         "trigger_id" => event.id })
      end

      # Records an event the gateway will not start a run for, such as a queue message the
      # trigger cannot map (§7.5): a rejected trigger event and its audit row, answered 422.
      sig { params(event: Contracts::TriggerEvent, reason: String).returns(Outcome) }
      def refuse(event, reason)
        reject(event, reason, status: 422)
      end

      # Records an event the agent's triggers chose not to act on, such as a PagerDuty
      # incident outside the trigger's services (§7.6): a rejected trigger event with the
      # reason, answered 200 so the sender does not retry it.
      sig { params(event: Contracts::TriggerEvent, reason: String).returns(Outcome) }
      def ignore(event, reason)
        @trail.record(event, accepted: false, reason: reason)
        Outcome.new(status: 200, body: { "ignored" => true, "reason" => reason, "trigger_id" => event.id })
      end

      private

      # The version the event runs: the active one, or the arm a canary routes it to
      # (Rollout::Router, deterministic in the dedupe key); 404 when none is registered.
      sig { params(event: Contracts::TriggerEvent).returns(Rollout::Selection) }
      def select_version(event)
        @versions.select(event.agent, event.dedupe_key) or
          raise HttpError.new(404, "agent #{event.agent} has no active version")
      end

      # Creates the pending run under the ledger's gate. Nil when it was admitted; otherwise
      # the reservation is released and the answer is the duplicate's 200 or the 503.
      sig do
        params(event: Contracts::TriggerEvent, version: Registry::AgentVersionRecord, run_id: String, now: String,
               trigger_index: T.untyped).returns(T.nilable(Outcome))
      end
      def admit(event, version, run_id, now, trigger_index)
        limit = admission_limit(version, event.source, trigger_index)
        admission = @store.admit_run(pending_run(event, version, run_id, now),
                                     max_parallel: limit, now_ms: @clock_ms.call, window_ms: @dedupe_window_ms)
        return nil if admission.status == Registry::Admission::ADMITTED

        @store.settle_quota(run_id: run_id, actual_usd_micros: 0)
        owner = admission.owner_run_id
        return @receipts.raced(event, owner) if owner

        reject(event, "max_parallel (#{limit}) reached for #{event.agent}")
      end

      sig { params(version: Registry::AgentVersionRecord, source: String, trigger_index: T.untyped).returns(Integer) }
      def admission_limit(version, source, trigger_index)
        trigger = TriggerLimits.max_parallel(version.triggers, source: source, index: trigger_index)
        trigger && trigger < @max_parallel ? trigger : @max_parallel
      end

      sig { params(event: Contracts::TriggerEvent, reason: String, status: Integer).returns(Outcome) }
      def reject(event, reason, status: 503)
        @trail.record(event, accepted: false, reason: reason)
        @trail.audit(nil, "trigger_rejected", event, @clock.call, { "agent" => event.agent.to_s, "reason" => reason })
        @logger.warn("trigger rejected trigger_id=#{event.id} agent=#{event.agent} reason=#{reason}")
        Outcome.new(status: status, body: { "error" => reason, "trigger_id" => event.id })
      end

      # Reserves the plan's `max_usd_micros` under the agent's quotas, its team's caps (unless
      # the trigger is critical and the team lets critical triggers bypass them), and, unless
      # the trigger is critical, the platform daily cap (design §13). Nil when the reservation
      # was taken; otherwise the 503 to answer with.
      sig do
        params(event: Contracts::TriggerEvent, version: Registry::AgentVersionRecord, run_id: String, now: String)
          .returns(T.nilable(Outcome))
      end
      def reserve_quota(event, version, run_id, now)
        quotas = version.plan.quotas
        critical = event.priority == CRITICAL
        team = @team_caps.for(event.agent.team)
        team = nil if team && critical && team.critical_bypass
        decision = @store.reserve_quota(agent: event.agent, run_id: run_id,
                                        amount_usd_micros: version.plan.budget.max_usd_micros,
                                        daily_cap_micros: quotas.daily_usd_micros,
                                        monthly_cap_micros: quotas.monthly_usd_micros, now: now,
                                        team_daily_cap_micros: team&.daily_usd_micros,
                                        team_monthly_cap_micros: team&.monthly_usd_micros,
                                        platform_daily_cap_micros: critical ? nil : @platform_daily_usd_micros)
        return nil if decision.ok

        rejected = reject(event, "quota_exceeded: #{decision.reason}")
        Outcome.new(status: 503, body: rejected.body.merge("error" => "quota_exceeded", "reason" => decision.reason,
                                                           "usage" => decision.usage.to_h))
      end

      sig do
        params(event: Contracts::TriggerEvent, version: Registry::AgentVersionRecord, run_id: String, now: String)
          .returns(Registry::RunRecord)
      end
      def pending_run(event, version, run_id, now)
        Registry::RunRecord.new(
          run_id: run_id, agent: event.agent, bundle_hash: version.bundle_hash, trigger_id: event.id,
          lineage: Contracts::Lineage.new(root_run_id: run_id), status: Contracts::RunStatus::PENDING,
          started_at: now, workflow_id: Launcher.workflow_id(event.agent, event.dedupe_key),
          workflow_namespace: @launcher.namespace
        )
      end

      sig do
        params(event: Contracts::TriggerEvent, selection: Rollout::Selection, run_id: String,
               workflow_id: String, now: String).void
      end
      def persist_accepted(event, selection, run_id, workflow_id, now)
        @trail.record(event, accepted: true, run_id: run_id)
        @trail.audit(run_id, "trigger_accepted", event, now,
                     { "bundle_hash" => selection.version.bundle_hash, "workflow_id" => workflow_id,
                       "priority" => event.priority, **selection.audit_detail })
      end

      sig do
        params(event: Contracts::TriggerEvent, version: Registry::AgentVersionRecord, run_id: String)
          .returns(Launcher::StartResult)
      end
      def launch(event, version, run_id)
        @launcher.start(@launcher.build_run_input(run_id: run_id, version: version, event: event))
      rescue StandardError => e
        now = @clock.call
        @logger.error("workflow start failed run_id=#{run_id} error=#{e.class}: #{e.message}")
        @store.update_run(run_id, { status: Contracts::RunStatus::FAILED, finished_at: now,
                                    outcome: Contracts::RunOutcome.new(status: Contracts::RunStatus::FAILED,
                                                                       summary: "workflow start failed").to_h })
        @store.settle_quota(run_id: run_id, actual_usd_micros: 0)
        @store.release_receipt(event_id: event.id, run_id: run_id) # so a retry of the event may start it
        @trail.audit(run_id, "launch_failed", event, now, { "error" => e.class.name })
        raise HttpError.new(502, "failed to start workflow")
      end
    end
  end
end

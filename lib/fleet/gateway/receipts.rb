# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/registry"
require "fleet/gateway/http_error"
require "fleet/gateway/launcher"
require "fleet/gateway/trail"

module Fleet
  module Gateway
    # The gateway's side of trigger-event receipts (design §7.3 step 4, §8.8a "trigger
    # events are idempotent on event id"). A receipt is the event's idempotency token:
    # admission claims it for the run it creates, and it is consumed once Temporal confirmed
    # a workflow for that run (a start, or an attach to the execution that already owns the
    # dedupe key).
    #
    # A re-sent copy of the event (an SQS redelivery, a database poll retried, a webhook
    # sender's retry) is answered from the receipt before anything is reserved:
    #
    # - consumed, or the owner run left `pending` (its workflow moved it): 200 duplicate,
    #   nothing starts;
    # - claimed but never consumed, owner still `pending`: the gateway that admitted it died
    #   or lost Temporal's reply before confirming the start. The copy takes the receipt's
    #   restart lease and re-issues the start for the same run, its recorded version and the
    #   same workflow id with USE_EXISTING: if the first start had landed, Temporal returns
    #   that execution and nothing new starts. Then the receipt is consumed and the answer is
    #   200 `restarted`. The owner's quota reservation is still open, so nothing is
    #   reserved. A failed restart answers 502 and leaves the receipt claimed, so the sender
    #   retries it;
    # - claimed and another start began inside the lease (the first delivery still starting,
    #   or a concurrent copy restarting): 503 `start_in_progress`, retried by the sender;
    # - a pending run the reaper closed as orphaned released its receipt with the close, so
    #   the copy finds none and is admitted as a new run.
    #
    # The lease is a timestamp on the receipt taken under its row lock (Ledger#redeliver),
    # not a lock held across the Temporal call, so a slow or unreachable Temporal never holds
    # a database connection or blocks the reaper.
    class Receipts
      extend T::Sig

      # The trigger-event reason recorded for a re-sent event that started nothing.
      DUPLICATE_EVENT = "duplicate_event"
      # ... for one that re-issued its run's start.
      RESTARTED = "restarted"
      # ... for one that arrived while another start of its run was under way.
      START_IN_PROGRESS = "start_in_progress"
      # How long a start (the admission's, or a restart) holds the receipt before a re-sent
      # copy may restart the run: longer than a Temporal start and describe take.
      LEASE_MS = 30_000

      MsClock = T.type_alias { T.proc.returns(Integer) }

      sig do
        params(store: Registry::Store, launcher: Launcher, logger: Log, trail: Trail, clock: T.proc.returns(String),
               clock_ms: MsClock, window_ms: Integer, lease_ms: Integer).void
      end
      def initialize(store:, launcher:, logger:, trail:, clock:, clock_ms:, window_ms:, lease_ms: LEASE_MS) # rubocop:disable Metrics/ParameterLists
        @store = store
        @launcher = launcher
        @logger = logger
        @trail = trail
        @clock = clock
        @clock_ms = clock_ms
        @window_ms = window_ms
        @lease_ms = lease_ms
      end

      # The answer for an event whose id holds a live receipt; nil when it holds none and the
      # event is to be admitted as new.
      sig { params(event: Contracts::TriggerEvent).returns(T.nilable(Outcome)) }
      def redelivered(event)
        decision = @store.redeliver(event_id: event.id, workflow_id: workflow_id(event), now_ms: @clock_ms.call,
                                    window_ms: @window_ms, lease_ms: @lease_ms)
        owner = decision.owner_run_id
        return nil if owner.nil?

        case decision.status
        when Registry::Redelivery::RESTART then restart(event, owner)
        when Registry::Redelivery::BUSY then busy(event, owner)
        else duplicate(event, owner)
        end
      end

      # Admission found the receipt claimed by `owner` although `redelivered` found none a
      # moment earlier: a concurrent copy of the event claimed it in between.
      sig { params(event: Contracts::TriggerEvent, owner: String).returns(Outcome) }
      def raced(event, owner)
        redelivered(event) || busy(event, owner)
      end

      # Temporal confirmed a workflow for `run_id`, the run the event's receipt names.
      sig { params(event: Contracts::TriggerEvent, run_id: String).void }
      def consume(event, run_id)
        @store.consume_receipt(event_id: event.id, run_id: run_id, now_ms: @clock_ms.call)
      end

      # The dedupe key already had a running execution: the pending run `run_id` is closed
      # and the event is re-recorded against the run that owns the workflow.
      sig { params(event: Contracts::TriggerEvent, run_id: String, result: Launcher::StartResult).void }
      def settle_duplicate(event, run_id, result)
        now = @clock.call
        summary = "duplicate of #{result.run_id} (workflow #{result.workflow_id})"
        @store.update_run(run_id, { status: Contracts::RunStatus::CANCELED, finished_at: now,
                                    outcome: Contracts::RunOutcome.new(status: Contracts::RunStatus::CANCELED,
                                                                       summary: summary).to_h })
        @store.settle_quota(run_id: run_id, actual_usd_micros: 0)
        @trail.record(event, accepted: true, run_id: result.run_id, reason: "deduplicated")
        @trail.audit(run_id, "trigger_deduplicated", event, now, { "owner_run_id" => result.run_id })
      end

      private

      sig { params(event: Contracts::TriggerEvent).returns(String) }
      def workflow_id(event) = Launcher.workflow_id(event.agent, event.dedupe_key)

      # The event id already started `owner` (or `owner` is under way): nothing new starts.
      sig { params(event: Contracts::TriggerEvent, owner: String).returns(Outcome) }
      def duplicate(event, owner)
        @trail.record(event, accepted: true, run_id: owner, reason: DUPLICATE_EVENT)
        @trail.audit(owner, "trigger_duplicate_event", event, @clock.call, { "workflow_id" => workflow_id(event) })
        @logger.info("trigger duplicate trigger_id=#{event.id} agent=#{event.agent} run_id=#{owner}")
        Outcome.new(status: 200, body: { "run_id" => owner, "workflow_id" => workflow_id(event), "started" => false,
                                         "trigger_id" => event.id, "duplicate" => true })
      end

      sig { params(event: Contracts::TriggerEvent, owner: String).returns(Outcome) }
      def busy(event, owner)
        @trail.record(event, accepted: true, run_id: owner, reason: START_IN_PROGRESS)
        @logger.info("trigger start in progress trigger_id=#{event.id} agent=#{event.agent} run_id=#{owner}")
        Outcome.new(status: 503, body: { "error" => START_IN_PROGRESS, "run_id" => owner, "trigger_id" => event.id })
      end

      # Re-issues the start of the pending run `owner`, then consumes the receipt.
      sig { params(event: Contracts::TriggerEvent, owner: String).returns(Outcome) }
      def restart(event, owner)
        result = start_again(event, owner)
        if result.started
          @trail.record(event, accepted: true, run_id: owner, reason: RESTARTED)
        else
          settle_duplicate(event, owner, result)
        end
        consume(event, owner)
        @trail.audit(owner, "trigger_restarted", event, @clock.call,
                     { "workflow_id" => result.workflow_id, "owner_run_id" => result.run_id })
        @logger.info("trigger restarted trigger_id=#{event.id} agent=#{event.agent} run_id=#{owner}")
        Outcome.new(status: 200, body: { "run_id" => result.run_id, "workflow_id" => result.workflow_id,
                                         "started" => result.started, "trigger_id" => event.id,
                                         "duplicate" => true, "restarted" => true })
      end

      # The start the admission made, again: the run's own version (not the active one) and
      # the event, so the workflow id and its input are the first start's.
      sig { params(event: Contracts::TriggerEvent, owner: String).returns(Launcher::StartResult) }
      def start_again(event, owner)
        run = @store.get_run(owner) or raise ArgumentError, "run #{owner} is gone"
        version = @store.find_agent_version(run.agent, bundle_hash: run.bundle_hash) or
          raise ArgumentError, "agent version #{run.bundle_hash} of #{run.agent} is gone"
        @launcher.start(@launcher.build_run_input(run_id: owner, version: version, event: event))
      rescue StandardError => e
        @logger.error("workflow restart failed run_id=#{owner} error=#{e.class}: #{e.message}")
        @trail.audit(owner, "restart_failed", event, @clock.call, { "error" => e.class.name })
        raise HttpError.new(502, "failed to restart workflow")
      end
    end
  end
end

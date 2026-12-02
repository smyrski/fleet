# typed: strict
# frozen_string_literal: true

require "time"
require "temporalio/activity"
require "temporalio/workflow"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/vault"
require "fleet/control/workflow_probe"
require "fleet/control/sandbox/backend"
require "fleet/control/sandbox/local_backend"
require "fleet/control/sandbox/kubernetes_backend"
require "fleet/control/local_sandbox_sweep"
require "fleet/control/kubernetes_sandbox_sweep"
require "fleet/control/run_teardown"
require "fleet/control/run_reconciler"
require "fleet/control/spend_reconciler"

module Fleet
  module Control
    # Reconciles runs, sandboxes and credentials against Temporal and the registry (design
    # §8.7, §10, §12). One pass, bounded in every part:
    #
    # 1. Active runs (RunReconciler): a run whose workflow is missing, closed or running for
    #    another run is closed by compare-and-set with a reason, its reservation settled to
    #    its ledger spend and its trigger receipt released; its sandbox is stopped and its
    #    credentials revoked (RunTeardown), and its closed ancestors' spend reconciled. A run
    #    whose workflow runs, or cannot be checked, is never touched. Without a Temporal
    #    client this step is skipped: nothing can be checked.
    # 2. Local sandbox processes (LocalSandboxSweep) and Kubernetes sandbox objects
    #    (KubernetesSandboxSweep) whose run is closed, or unknown and abandoned, are stopped or
    #    deleted, and their runs' credentials ended.
    # 3. Recently finished runs whose row spend differs from the ledger are corrected
    #    (SpendReconciler), `grace_seconds` after they finish.
    # 4. Trigger-event receipts older than the gateway's dedupe window are pruned, at most
    #    `RECEIPT_BATCH` per statement and `RECEIPT_BATCHES` statements per pass.
    # 5. Live stream rows (design §17) of runs finished more than `stream_retention_ms` ago
    #    are pruned in the same bounded way; their findings and transcripts are kept.
    #
    # Every reconciliation is audited with actor `reaper`; the SIEM export's `reaper`
    # category carries them. Concurrent passes (two replicas, a retried tick) are safe: each
    # close is a compare-and-set, every teardown step is idempotent, and the scan cursors
    # advance by compare-and-set.
    class Reaper
      extend T::Sig

      RECEIPT_BATCH = 1_000
      RECEIPT_BATCHES = 10
      DEFAULT_RECEIPT_WINDOW_MS = T.let(168 * 3_600_000, Integer) # FLEET_TRIGGER_DEDUPE_HOURS default
      DEFAULT_STREAM_RETENTION_MS = T.let(72 * 3_600_000, Integer) # FLEET_STREAM_RETENTION_HOURS default

      class Result < T::Struct
        include Contracts::Serializable

        const :checked, Integer
        const :swept, T::Array[String]
        const :settled, T::Array[String], default: []
        const :closed, T::Array[String], default: []
        const :local, T::Array[String], default: []
        const :kubernetes, T::Array[String], default: []
        const :released, T::Array[String], default: []
        const :spend_reconciled, T::Array[String], default: []
        const :receipts_pruned, Integer, default: 0
        const :stream_events_pruned, Integer, default: 0
        const :errors, T::Hash[String, String], default: {}
      end

      # `workflows` nil (no Temporal client) skips the run pass. `grace_seconds` is how long
      # an unknown run's Kubernetes objects and a finished run's spend are left to settle.
      sig do
        params(store: Registry::Store, backends: T::Hash[String, Sandbox::Backend], clock: T.proc.returns(Time),
               vault: T.nilable(Vault), workflows: T.nilable(WorkflowProbe), grace_seconds: Integer,
               pending_grace_ms: Integer, receipt_window_ms: Integer, stream_retention_ms: Integer).void
      end
      def initialize(store:, backends:, clock: -> { Time.now.utc }, vault: nil, workflows: nil, # rubocop:disable Metrics/ParameterLists
                     grace_seconds: 600, pending_grace_ms: 600_000, receipt_window_ms: DEFAULT_RECEIPT_WINDOW_MS,
                     stream_retention_ms: DEFAULT_STREAM_RETENTION_MS)
        @store = store
        @backends = backends
        @workflows = workflows
        @grace_ms = T.let(grace_seconds * 1000, Integer)
        @pending_grace_ms = pending_grace_ms
        @receipt_window_ms = receipt_window_ms
        @stream_retention_ms = stream_retention_ms
        @clock = clock
        @teardown = T.let(RunTeardown.new(store: store, backends: backends, vault: vault, clock: clock), RunTeardown)
        @spend = T.let(SpendReconciler.new(store: store, clock: clock, delay_ms: @grace_ms), SpendReconciler)
      end

      sig { returns(Result) }
      def sweep
        tally = RunReconciler::Tally.new
        reconciler&.sweep(tally)
        errors = tally.errors
        local = sweep_local(errors)
        kubernetes = sweep_kubernetes(errors)
        spend = tally.spend_reconciled + @spend.sweep(errors: errors)
        Result.new(checked: tally.checked, swept: tally.swept, settled: tally.settled, closed: tally.closed,
                   local: local, kubernetes: kubernetes, released: tally.released, spend_reconciled: spend.uniq,
                   receipts_pruned: prune_receipts(@clock.call), stream_events_pruned: prune_streams(@clock.call),
                   errors: errors)
      end

      private

      sig { returns(T.nilable(RunReconciler)) }
      def reconciler
        workflows = @workflows
        return nil if workflows.nil?

        RunReconciler.new(store: @store, workflows: workflows, teardown: @teardown, spend: @spend, clock: @clock,
                          pending_grace_ms: @pending_grace_ms)
      end

      sig { params(now: Time).returns(Integer) }
      def prune_receipts(now)
        expired_at_ms = (now.to_i * 1000) + (now.nsec / 1_000_000) - @receipt_window_ms
        pruned = 0
        RECEIPT_BATCHES.times do
          count = @store.prune_receipts(expired_at_ms: expired_at_ms, limit: RECEIPT_BATCH)
          pruned += count
          break if count < RECEIPT_BATCH
        end
        pruned
      end

      sig { params(now: Time).returns(Integer) }
      def prune_streams(now)
        finished_before = (now - Rational(@stream_retention_ms, 1000)).utc.iso8601
        pruned = 0
        RECEIPT_BATCHES.times do
          count = @store.streams.prune(finished_before: finished_before, limit: RECEIPT_BATCH)
          pruned += count
          break if count < RECEIPT_BATCH
        end
        pruned
      end

      sig { params(errors: T::Hash[String, String]).returns(T::Array[String]) }
      def sweep_local(errors)
        local = @backends[Sandbox::LocalBackend::MODE]
        return [] unless local.is_a?(Sandbox::LocalBackend)

        LocalSandboxSweep.new(store: @store, backend: local, teardown: @teardown, clock: @clock).sweep(errors: errors)
      end

      sig { params(errors: T::Hash[String, String]).returns(T::Array[String]) }
      def sweep_kubernetes(errors)
        backend = @backends[Sandbox::KubernetesBackend::MODE]
        return [] unless backend.is_a?(Sandbox::KubernetesBackend)

        KubernetesSandboxSweep.new(store: @store, backend: backend, teardown: @teardown, clock: @clock,
                                   grace_ms: @grace_ms).sweep(errors: errors)
      rescue StandardError => e # the namespace could not be listed
        errors["kubernetes"] = "#{e.class}: #{e.message}"
        []
      end
    end

    # `reaper.sweep`: one pass of the reaper. Takes no meaningful input.
    class ReaperSweepActivity < Temporalio::Activity::Definition
      extend T::Sig

      activity_name "reaper.sweep"

      sig { params(reaper: Reaper).void }
      def initialize(reaper:)
        super()
        @reaper = reaper
      end

      sig { params(_raw: T.untyped).returns(T::Hash[String, T.untyped]) }
      def execute(_raw = nil)
        @reaper.sweep.to_h
      end
    end

    # Started every five minutes from a Temporal Schedule (see `Schedules.ensure_reaper`).
    class ReaperWorkflow < Temporalio::Workflow::Definition
      extend T::Sig

      workflow_name "ReaperWorkflow"

      TASK_QUEUE = "control"
      SWEEP_TIMEOUT_SECONDS = 240

      sig { params(_input: T.untyped).returns(T.untyped) }
      def execute(_input = nil)
        Temporalio::Workflow.execute_activity(
          "reaper.sweep", {}, task_queue: TASK_QUEUE, start_to_close_timeout: SWEEP_TIMEOUT_SECONDS,
                              retry_policy: Temporalio::RetryPolicy.new(max_attempts: 1)
        )
      end
    end
  end
end

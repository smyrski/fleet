# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/workflow_probe"
require "fleet/control/run_teardown"
require "fleet/control/spend_reconciler"

module Fleet
  module Control
    # The reaper's pass over runs still marked active (design §8.7). Each is judged by its
    # workflow in Temporal, in the namespace the run records: a run whose workflow is
    # missing, closed, or running for another run is orphaned: its workflow will never
    # write its terminal status. That covers a gateway that died before launch, a workflow
    # terminated without its `finally` (an operator's terminate, a subagent its parent
    # abandoned and Temporal terminated on the parent's close), and a child prepared but
    # never started. A pending run gets `pending_grace_ms` first, since its launch may still
    # be on its way; an open run needs none, since only its workflow moves it.
    #
    # An orphaned run is closed with `Ledger#close_orphaned_run`, a compare-and-set on the
    # status it was judged in, which settles its reservation and releases its trigger
    # receipt in the same transaction: of two reapers racing, exactly one closes, settles and
    # audits it. A pending run is also left open while its receipt shows a restart begun or
    # a start confirmed within `pending_grace_ms` before this pass (a re-sent copy of its
    # event re-issuing its start, design §7.3 step 4), since Temporal may have been asked
    # before that start landed; the receipt's row lock orders the two. The one that closed
    # it then tears it down (RunTeardown) and reconciles its closed ancestors' spend
    # (SpendReconciler). A run whose workflow is running, whose
    # namespace this Temporal server does not have, or that names no workflow at all is never
    # touched; one Temporal cannot be asked about is left for the next tick.
    #
    # A tick looks at `batch` runs after a cursor in the registry and wraps around at the
    # end, so a large set of long-running runs is covered over several ticks.
    class RunReconciler
      extend T::Sig

      CURSOR = "reaper:active_runs"
      BATCH = 200

      # What one pass did, for the reaper's result.
      class Tally < T::Struct
        prop :checked, Integer, default: 0
        prop :closed, T::Array[String], default: []
        prop :settled, T::Array[String], default: []
        prop :released, T::Array[String], default: []
        prop :swept, T::Array[String], default: []
        prop :spend_reconciled, T::Array[String], default: []
        prop :errors, T::Hash[String, String], default: {}
      end

      # How an orphaned run is closed.
      class Verdict < T::Struct
        const :status, String
        const :reason, String
        const :workflow_id, String
        const :workflow, WorkflowProbe::State
      end

      sig do
        params(store: Registry::Store, workflows: WorkflowProbe, teardown: RunTeardown, spend: SpendReconciler,
               clock: T.proc.returns(Time), pending_grace_ms: Integer, batch: Integer).void
      end
      def initialize(store:, workflows:, teardown:, spend:, clock:, pending_grace_ms:, batch: BATCH) # rubocop:disable Metrics/ParameterLists
        @store = store
        @workflows = workflows
        @teardown = teardown
        @spend = spend
        @clock = clock
        @pending_grace_ms = pending_grace_ms
        @batch = batch
      end

      sig { params(tally: Tally).void }
      def sweep(tally)
        now = @clock.call
        runs = page(now)
        tally.checked += runs.size
        runs.each do |run|
          reconcile(run, now, tally)
        rescue StandardError => e
          tally.errors[run.run_id] = "#{e.class}: #{e.message}"
        end
      end

      private

      sig { params(run: Registry::RunRecord, now: Time, tally: Tally).void }
      def reconcile(run, now, tally)
        return if pending?(run) && epoch_ms(Time.iso8601(run.started_at)) > epoch_ms(now) - @pending_grace_ms

        verdict = verdict(run)
        return if verdict.nil?

        result = close(run, verdict, now)
        return unless result.closed

        id = run.run_id
        tally.closed << id
        tally.settled << id if result.settled
        tally.released << id if result.released
        tally.swept << id if @teardown.call(id)
        tally.spend_reconciled.concat(@spend.ancestors(run))
      end

      # The next page of active runs after the cursor, from the start again once the end
      # was reached; the cursor moves to the page's last run, or back to the start.
      sig { params(now: Time).returns(T::Array[Registry::RunRecord]) }
      def page(now)
        cursor = @store.get_cursor(CURSOR)
        after = parse(cursor&.value)
        runs = @store.active_runs(after: after, limit: @batch)
        runs = @store.active_runs(after: nil, limit: @batch) if runs.empty? && after
        last = runs.last
        value = runs.size < @batch || last.nil? ? nil : JSON.generate([last.started_at, last.run_id])
        unless value == cursor&.value
          record = Registry::CursorRecord.new(key: CURSOR, value: value, updated_at: now.iso8601)
          @store.put_cursor(record, expected_version: cursor&.version) # a lost race keeps the other's position
        end
        runs
      end

      # Nil when the run is to be left alone; otherwise how to close it.
      sig { params(run: Registry::RunRecord).returns(T.nilable(Verdict)) }
      def verdict(run)
        workflow_id = run.workflow_id || audited_workflow_id(run)
        return nil if workflow_id.nil?

        state = @workflows.state(workflow_id, namespace: run.workflow_namespace)
        status, reason = judge(run, workflow_id, state)
        status && reason && Verdict.new(status: status, reason: reason, workflow_id: workflow_id, workflow: state)
      end

      sig do
        params(run: Registry::RunRecord, workflow_id: String, state: WorkflowProbe::State)
          .returns([T.nilable(String), T.nilable(String)])
      end
      def judge(run, workflow_id, state)
        failed = Contracts::RunStatus::FAILED
        case state.status
        when WorkflowProbe::MISSING then [failed, "orphaned: workflow #{workflow_id} does not exist"]
        when WorkflowProbe::CLOSED then [failed, "orphaned: workflow #{workflow_id} closed without finishing the run"]
        when WorkflowProbe::RUNNING
          owner = state.run_id
          return [nil, nil] if owner.nil? || owner == run.run_id

          if pending?(run)
            [Contracts::RunStatus::CANCELED, "orphaned: duplicate of #{owner} (workflow #{workflow_id})"]
          else
            [failed, "orphaned: workflow #{workflow_id} now runs #{owner}"]
          end
        else [nil, nil] # UNKNOWN: a namespace this server does not have
        end
      end

      # Rows written before runs recorded their workflow: the gateway's `trigger_accepted`
      # audit names it (in the reaper's own namespace).
      sig { params(run: Registry::RunRecord).returns(T.nilable(String)) }
      def audited_workflow_id(run)
        event = @store.audit_for_run(run.run_id).find { |e| e.kind == "trigger_accepted" }
        id = event&.detail&.fetch("workflow_id", nil)
        id.is_a?(String) ? id : nil
      end

      sig { params(run: Registry::RunRecord, verdict: Verdict, now: Time).returns(Registry::OrphanClose) }
      def close(run, verdict, now)
        spend = @store.spend_for_run(run.run_id)
        outcome = Contracts::RunOutcome.new(status: verdict.status, summary: verdict.reason, spend_usd_micros: spend)
        result = @store.close_orphaned_run(run_id: run.run_id, from_status: run.status, outcome: outcome,
                                           finished_at: now.iso8601, quiet_since_ms: epoch_ms(now) - @pending_grace_ms)
        return result unless result.closed

        @store.record_audit(Registry::AuditEvent.new(
                              run_id: run.run_id, actor: "reaper", created_at: now.iso8601,
                              kind: pending?(run) ? "reaper.closed_pending" : "reaper.closed_orphan",
                              detail: { "status" => verdict.status, "reason" => verdict.reason,
                                        "from_status" => run.status, "workflow_id" => verdict.workflow_id,
                                        "workflow_status" => verdict.workflow.closed_as || verdict.workflow.status,
                                        "spend_usd_micros" => spend, "quota_settled" => result.settled,
                                        "receipt_released" => result.released }
                            ))
        result
      end

      sig { params(run: Registry::RunRecord).returns(T::Boolean) }
      def pending?(run) = run.status == Contracts::RunStatus::PENDING

      sig { params(value: T.nilable(String)).returns(T.nilable(Registry::RunKey)) }
      def parse(value)
        return nil if value.nil?

        time, run_id = JSON.parse(value)
        time.is_a?(String) && run_id.is_a?(String) ? [time, run_id] : nil
      rescue JSON::ParserError
        nil
      end

      sig { params(time: Time).returns(Integer) }
      def epoch_ms(time) = (time.to_i * 1000) + (time.nsec / 1_000_000)
    end
  end
end

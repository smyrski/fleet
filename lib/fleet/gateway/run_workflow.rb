# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"

module Fleet
  module Gateway
    # Which workflow a run's signals go to (design §8.6): the one its row names
    # (`runs.workflow_id` in `runs.workflow_namespace`, recorded by whoever created the
    # run), never an audit event. A run is refused a signal when its row names no workflow,
    # names one in a namespace this gateway's launcher does not use, or has finished (a
    # closed workflow's id may already belong to a later run of the same dedupe key).
    # `started: true` also refuses a run still `pending`: one that lost the Temporal start
    # race stays pending, with the winner's workflow id, until the gateway cancels it, so
    # Slack routing only ever reaches a run whose own workflow took it past `pending`.
    module RunWorkflow
      extend T::Sig

      ACTIVE = T.let(
        [Contracts::RunStatus::PENDING, Contracts::RunStatus::RUNNING, Contracts::RunStatus::WAITING_HUMAN,
         Contracts::RunStatus::WAITING_APPROVAL].freeze, T::Array[String]
      )

      # Why `run` cannot be signaled through a launcher in `namespace`; nil when it can.
      sig { params(run: Registry::RunRecord, namespace: String, started: T::Boolean).returns(T.nilable(String)) }
      def self.refusal(run, namespace:, started: false)
        return "run #{run.run_id} has no workflow" if run.workflow_id.nil?

        recorded = run.workflow_namespace
        if recorded && recorded != namespace
          return "run #{run.run_id} runs in Temporal namespace #{recorded}, not #{namespace}"
        end
        return "run #{run.run_id} is #{run.status}" unless ACTIVE.include?(run.status)

        "run #{run.run_id} has not started its workflow" if started && run.status == Contracts::RunStatus::PENDING
      end

      # Operator signals, audited (and so exported to the SIEM) with who sent them; an
      # approval is audited where it is decided.
      OPERATOR = %w[cancel pause resume].freeze

      # Records a delivered operator signal as `run.signaled`; other signals record nothing.
      sig do
        params(store: Registry::Store, run_id: String, name: String, actor: String, workflow_id: String).void
      end
      def self.audit_signal(store, run_id:, name:, actor:, workflow_id:)
        return unless OPERATOR.include?(name)

        store.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: "run.signaled", actor: actor,
                                                    detail: { "signal" => name, "workflow_id" => workflow_id },
                                                    created_at: Time.now.utc.iso8601))
      end
    end
  end
end

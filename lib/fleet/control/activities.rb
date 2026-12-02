# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "temporalio/activity"
require "sorbet-runtime"
require "fleet/appa_identity"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/notifier"

module Fleet
  module Control
    # Base for the registry-backed control activities: injected store, notifier, clock, and
    # the audit helper every one of them uses.
    class RegistryActivity < Temporalio::Activity::Definition
      extend T::Sig

      Payload = T.type_alias { T::Hash[String, T.untyped] }

      sig { params(store: Registry::Store, notifier: T.nilable(Notifier), clock: T.proc.returns(Time)).void }
      def initialize(store:, notifier: nil, clock: -> { Time.now.utc })
        super()
        @store = store
        @notifier = T.let(notifier || Notifier.new, Notifier)
        @clock = clock
      end

      private

      sig { returns(String) }
      def now
        @clock.call.iso8601
      end

      sig { params(run_id: T.nilable(String), kind: String, detail: Payload, actor: String).void }
      def audit(run_id, kind, detail, actor: "platform")
        @store.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: kind, actor: actor, detail: detail,
                                                     created_at: now))
      end
    end

    # `notify.message({run_id, channel, text, kind})`: deliver through the configured sink
    # and record the delivery in the audit trail.
    class NotifyActivity < RegistryActivity
      extend T::Sig

      activity_name "notify.message"

      sig { params(raw: Payload).returns(Payload) }
      def execute(raw)
        message = Notifier::Message.from_hash(raw)
        sink = @notifier.deliver(message)
        audit(message.run_id, "notify.message", { "kind" => message.kind, "channel" => message.channel, "sink" => sink,
                                                  "text" => message.text })
        { "run_id" => message.run_id, "delivered" => true, "sink" => sink }
      end
    end

    # `approval.request({request: ApprovalRequest, tool_name, risk})` (the workflow's
    # Payloads::ApprovalRequestInput): persist the request, notify approvers with the id
    # and the exact call they would be approving. The decision arrives as a workflow signal
    # from the gateway (Slack button, CLI, UI), not through this activity.
    class ApprovalRequestActivity < RegistryActivity
      extend T::Sig

      activity_name "approval.request"

      sig { params(raw: Payload).returns(Payload) }
      def execute(raw)
        request = Contracts::ApprovalRequest.from_hash(raw.fetch("request"))
        existing = @store.find_approval(request.id)
        @store.record_approval(Registry::ApprovalRecord.new(request: request, created_at: now)) if existing.nil?
        sink = @notifier.deliver(Notifier::Message.approval(request))
        audit(request.run_id, "approval.requested",
              { "request_id" => request.id, "call" => request.call.to_h, "credential" => request.credential,
                "risk" => raw["risk"], "sink" => sink, "duplicate" => !existing.nil?,
                "tainted_by" => request.tainted_by })
        { "request_id" => request.id }
      end
    end

    # `approval.record_decision(ApprovalDecision)`: persist the decision the workflow
    # received, with a write that only lands on an undecided request (Store#decide_approval).
    # Idempotent: recording the same decision twice is a no-op. A different decision for an
    # already-decided request is refused without retry, except on a request the OpenAPPA
    # authority opened (`<run>:appa:<call>`): the gateway records those itself, so when the
    # workflow's timeout raced a click whose signal it missed, the recorded decision stands
    # (every later consult is answered from it) and the activity reports it (`recorded`).
    class ApprovalDecisionActivity < RegistryActivity
      extend T::Sig

      activity_name "approval.record_decision"

      TIMEOUT_APPROVER = "timeout"

      sig { params(raw: Payload).returns(Payload) }
      def execute(raw)
        decision = Contracts::ApprovalDecision.from_hash(raw)
        record = @store.find_approval(decision.request_id)
        raise unknown(decision) if record.nil?

        if @store.decide_approval(decision)
          audit(record.request.run_id, "approval.decided",
                { "request_id" => decision.request_id, "approved" => decision.approved, "note" => decision.note },
                actor: decision.approver)
          return with_token({ "request_id" => decision.request_id, "approved" => decision.approved,
                              "recorded" => true }, decision, record, raw)
        end

        decided_before(decision, record, raw)
      end

      private

      # The request was already decided: the same decision again (a retried activity) answers
      # as recorded; a different one is refused, except for an OpenAPPA authority request,
      # whose first decision stands.
      sig { params(decision: Contracts::ApprovalDecision, record: Registry::ApprovalRecord, raw: Payload).returns(Payload) }
      def decided_before(decision, record, raw)
        previous = T.must(T.must(@store.find_approval(decision.request_id)).decision)
        same = previous.to_h == decision.to_h
        raise already_decided(decision, previous) unless same || AppaIdentity.authority_request?(decision.request_id)

        with_token({ "request_id" => decision.request_id, "approved" => previous.approved, "recorded" => same },
                   previous, record, raw)
      end

      # A granted approval of a call the workflow names (`approved_call`: the call as it will
      # run, the tool's pinned argument names, the approval's timeout) gets a single-use
      # approval token (Registry::ApprovalTokens), which goes back to the workflow for that
      # one call. A denial or a timeout's decision gets none. A retried activity issues a fresh
      # token in place of the unconsumed one. The audit records only that one was issued.
      sig do
        params(answer: Payload, decision: Contracts::ApprovalDecision, record: Registry::ApprovalRecord,
               raw: Payload).returns(Payload)
      end
      def with_token(answer, decision, record, raw)
        approved_call = raw["approved_call"]
        return answer unless decision.approved && decision.approver != TIMEOUT_APPROVER && approved_call.is_a?(Hash)

        token = issue_token(decision.request_id, record.request.run_id, approved_call)
        return answer if token.nil?

        audit(record.request.run_id, "approval.token_issued", { "request_id" => decision.request_id })
        answer.merge("approval_token" => token)
      end

      sig { params(request_id: String, run_id: String, approved_call: Payload).returns(T.nilable(String)) }
      def issue_token(request_id, run_id, approved_call)
        call = Contracts::ToolCall.from_hash(approved_call.fetch("call"))
        token, digest = Registry::ApprovalTokens.mint
        issued = @clock.call
        record = Registry::ApprovalTokenRecord.new(
          digest: digest, approval_id: request_id, run_id: run_id, call_id: call.id,
          tool: approved_call.fetch("tool"), issued_at: issued.iso8601,
          args_digest: Registry::ApprovalTokens.args_digest(call.arguments, approved_call.fetch("pinned")),
          expires_at: (issued + Integer(approved_call.fetch("expires_in_seconds"))).iso8601
        )
        @store.approval_tokens.issue(record) ? token : nil
      end

      sig { params(decision: Contracts::ApprovalDecision).returns(Temporalio::Error::ApplicationError) }
      def unknown(decision)
        Temporalio::Error::ApplicationError.new("unknown approval request #{decision.request_id}",
                                                type: "UnknownApproval", non_retryable: true)
      end

      sig do
        params(decision: Contracts::ApprovalDecision, previous: Contracts::ApprovalDecision)
          .returns(Temporalio::Error::ApplicationError)
      end
      def already_decided(decision, previous)
        Temporalio::Error::ApplicationError.new(
          "approval #{decision.request_id} already decided by #{previous.approver}",
          type: "AlreadyDecided", non_retryable: true
        )
      end
    end

    # `registry.create_run(RunRecord)`: idempotent on run_id.
    class CreateRunActivity < RegistryActivity
      extend T::Sig

      activity_name "registry.create_run"

      sig { params(raw: Payload).returns(Payload) }
      def execute(raw)
        record = Registry::RunRecord.from_hash(raw)
        created = @store.get_run(record.run_id).nil?
        @store.create_run(record)
        if created
          audit(record.run_id, "run_started", { "agent" => record.agent.to_s, "trigger_id" => record.trigger_id })
        end
        { "run_id" => record.run_id, "created" => created }
      end
    end

    # `registry.finish_run({run_id, outcome})`: settle spend from the ledger, replace the
    # run's quota reservation with it (design §13), and close the run.
    class FinishRunActivity < RegistryActivity
      extend T::Sig

      activity_name "registry.finish_run"

      sig { params(raw: Payload).returns(Payload) }
      def execute(raw)
        run_id = raw.fetch("run_id")
        outcome = Contracts::RunOutcome.from_hash(raw.fetch("outcome"))
        spend = @store.spend_for_run(run_id)
        settled = Contracts::RunOutcome.from_hash(outcome.to_h.merge("spend_usd_micros" => spend))
        @store.update_run(run_id, { status: settled.status, finished_at: now, outcome: settled.to_h,
                                    spend_usd_micros: spend, turns: settled.turns, tool_calls: settled.tool_calls })
        reserved = @store.settle_quota(run_id: run_id, actual_usd_micros: spend)
        audit(run_id, "run_finished", { "status" => settled.status, "spend_usd_micros" => spend,
                                        "turns" => settled.turns, "quota_settled" => reserved })
        { "run_id" => run_id, "status" => settled.status, "spend_usd_micros" => spend }
      end
    end

    # `cost.settle({run_id})`: copy the ledger total onto the run record. Keyed by run_id so
    # a retry rewrites the same number.
    class CostSettleActivity < RegistryActivity
      extend T::Sig

      activity_name "cost.settle"

      sig { params(raw: Payload).returns(Payload) }
      def execute(raw)
        run_id = raw.fetch("run_id")
        spend = @store.spend_for_run(run_id)
        @store.update_run(run_id, { spend_usd_micros: spend })
        audit(run_id, "cost_settled", { "spend_usd_micros" => spend })
        { "run_id" => run_id, "spend_usd_micros" => spend }
      end
    end
  end
end

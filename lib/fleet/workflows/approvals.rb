# typed: strict
# frozen_string_literal: true

require "time"
require "fleet/appa_identity"
require "fleet/call_credentials"
require "fleet/contracts"
require "fleet/workflows/commands"
require "fleet/workflows/policy"
require "fleet/workflows/results"
require "fleet/workflows/state"
require "fleet/workflows/taint_gate"

module Fleet
  module Workflows
    # Approval requests and decisions for one tool call (design §14). A decision is audited
    # before the call proceeds; a timeout follows ApprovalSpec.on_timeout. The request is
    # either raised here (a YAML `require_approval`) or opened by the gateway's OpenAPPA
    # authority for the run's `execute_remedy_plan` call (`await!`); both are waited for the
    # same way, durably, and the decision lands on the request record either way.
    class Approvals
      extend T::Sig

      AUTHORITY_REASON = "OpenAPPA asks the fleet-approval authority"

      sig { params(input: Contracts::RunInput, state: State, clock: T.proc.returns(Float)).void }
      def initialize(input, state, clock)
        @input = input
        @state = state
        @clock = clock
      end

      # For a decision that grants the current call's approval (not a timeout's) of a platform
      # tool service's tool, the only kind that can use an approval token: the call as the tool
      # invocation will send it, its tool, the tool's pinned argument names and the approval's
      # timeout, which control binds the call's approval token to.
      sig { returns(T.nilable(T::Hash[String, T.untyped])) }
      def approved_call
        decision = @state.pending_decision
        return nil unless decision&.approved && @state.approved && decision.approver != "timeout"

        call = Results.current_call(@state)
        tool = T.must(@input.plan.tools.find { |t| t.name == call.name })
        return nil unless service_tool?(tool)

        { "call" => Results.invocation(call, tool, @state.findings).to_h,
          "tool" => tool.name.delete_prefix("#{tool.server}__"), "pinned" => tool.pinned_arguments.keys,
          "expires_in_seconds" => @input.plan.approvals.timeout_seconds }
      end

      sig { params(tool: Contracts::ToolSchema).returns(T::Boolean) }
      def service_tool?(tool) = @input.plan.mcp_servers.any? { |s| s.service && s.name == tool.server }

      # The request names the credentials the approved call will run with
      # (CallCredentials): for a platform tool service's write tool, its write binding, which
      # the service leases only with the call's single-use approval token (ADR-0011).
      sig { params(call: Contracts::ToolCall, tool: Contracts::ToolSchema, reason: String).void }
      def request!(call, tool, reason)
        spec = @input.plan.approvals
        credential = CallCredentials.label(@input.plan, call)
        @state.pending_approval = Contracts::ApprovalRequest.new(
          id: "#{@input.run_id}:#{@state.turn}:#{call.id}", run_id: @input.run_id, turn: @state.turn, call: call,
          reason: "#{reason}; model reason: #{call.arguments['reason'] || tool.description}", credential: credential,
          approvers: spec.approvers, channel: spec.channel || @input.plan.output_channel,
          expires_at: Time.at(@clock.call + spec.timeout_seconds).utc.iso8601,
          tainted_by: TaintGate.new(@input, @state).sources(call, tool)
        )
        @state.phase = Phase::APPROVAL_REQUEST
      end

      # The sandbox reported that the remedy `call` consulted the OpenAPPA authority and the
      # gateway opened (or found) `request_id`, recorded and posted it, but nobody decided it
      # yet. Nothing needs raising, so the workflow goes straight to the wait, with the
      # gateway's expiry (the plan's timeout from the consult) and the plan's on_timeout.
      sig { params(call: Contracts::ToolCall, request_id: String).void }
      def await!(call, request_id)
        spec = @input.plan.approvals
        @state.pending_approval = Contracts::ApprovalRequest.new(
          id: request_id, run_id: @input.run_id, turn: @state.turn, call: call, reason: AUTHORITY_REASON,
          approvers: spec.approvers, channel: spec.channel || @input.plan.output_channel,
          expires_at: Time.at(@clock.call + spec.timeout_seconds).utc.iso8601
        )
        @state.phase = Phase::WAITING_APPROVAL
      end

      # The decision a call waiting on the OpenAPPA authority is recorded under.
      sig { returns(Contracts::PolicyDecision) }
      def authority_decision
        Contracts::PolicyDecision.new(action: Policy::REQUIRE_APPROVAL, source: AppaIdentity::REMEDY_SOURCE,
                                      reason: AUTHORITY_REASON)
      end

      sig { params(tool: Contracts::ToolSchema).returns(Commands::RequestApproval) }
      def command(tool)
        Commands::RequestApproval.new(input: Payloads::ApprovalRequestInput.new(
          request: T.must(@state.pending_approval), tool_name: tool.name, risk: tool.risk
        ))
      end

      sig { void }
      def requested
        @state.phase = Phase::WAITING_APPROVAL
      end

      # Applies a decision when it matches the pending request; stale ids are ignored.
      sig { params(decision: Contracts::ApprovalDecision).void }
      def decided(decision)
        pending = @state.pending_approval
        return if pending.nil? || pending.id != decision.request_id

        note = decision.note ? " (#{decision.note})" : ""
        resolve!(decision, denial: "denied: approval denied by #{decision.approver}#{note}")
      end

      sig { void }
      def timed_out
        spec = @input.plan.approvals
        request = T.must(@state.pending_approval)
        decision = Contracts::ApprovalDecision.new(request_id: request.id, approved: spec.on_timeout == "approve",
                                                   approver: "timeout",
                                                   note: "no decision within #{spec.timeout_seconds}s")
        resolve!(decision, denial: "denied: approval timed out after #{spec.timeout_seconds}s")
      end

      # Clears any approval state after the audit event is recorded.
      sig { void }
      def audited
        @state.pending_audit = nil
        @state.pending_decision = nil
        @state.phase = Phase::TOOL_INVOKE if @state.approved
      end

      private

      sig { params(decision: Contracts::ApprovalDecision, denial: String).void }
      def resolve!(decision, denial:)
        request = T.must(@state.pending_approval)
        approved = decision.approved
        actor = decision.approver
        @state.pending_approval = nil
        @state.pending_decision = decision
        @state.pending_audit = Payloads::RecordAuditInput.new(
          run_id: @input.run_id, kind: "approval_decided", actor: actor,
          detail: { "request_id" => request.id, "approved" => approved, "call" => request.call.to_h }
        )
        if approved
          @state.approved = true
          @state.approval_id = request.id
        else
          Results.complete!(@state, @input, denial, denied_detail(request))
        end
        @state.phase = Phase::AUDIT
      end

      # The decision that asked for the approval (the YAML policy's or taint's, or OpenAPPA's
      # for a remedy), and the approval that denied the call.
      sig { params(request: Contracts::ApprovalRequest).returns(Results::Detail) }
      def denied_detail(request)
        tool = T.must(@input.plan.tools.find { |t| t.name == request.call.name })
        decision = if tool.source == AppaIdentity::REMEDY_SOURCE
                     authority_decision
                   else
                     TaintGate.new(@input, @state).decide(request.call, tool)
                   end
        Results::Detail.new(status: Results::Status::DENIED, decision: decision, approval_id: request.id)
      end
    end
  end
end

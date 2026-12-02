# typed: strict
# frozen_string_literal: true

module Ui
  # The approvals inbox (design §14): pending requests with the exact call they would
  # approve, and the Approve / Deny forms. A decision is an `approval` signal to the run's
  # workflow carrying the current UI user as approver; the workflow records it through the
  # `approval.record_decision` activity, which is what the detail page then shows. Only
  # the request's `approvers` (or anyone on the team when it names none) may decide.
  class ApprovalsController < BaseController
    extend T::Sig

    DECISIONS = T.let({ "approve" => true, "deny" => false }.freeze, T::Hash[String, T::Boolean])

    sig { void }
    def index
      render :index, locals: { approvals: queries.pending_approvals(teams: teams) }
    end

    sig { void }
    def show
      approval, run = find_approval
      render :show, locals: { approval: approval, can_decide: user.can_approve?(run.agent.team,
                                                                                approval.request.approvers) }
    end

    sig { void }
    def decide
      approval, run = find_approval
      approved = DECISIONS[params[:decision].to_s]
      raise NotFound, "unknown decision #{params[:decision]}" if approved.nil?

      request = approval.request
      raise Forbidden, "#{user.id} is not an approver of #{request.id}" unless user.can_approve?(run.agent.team,
                                                                                                 request.approvers)

      signal_decision(request, approved)
      redirect_to ui_approval_path(request.id), status: :see_other
    end

    private

    # A request the OpenAPPA authority opened is decided in the registry, where the run's
    # next consult reads it, and the authority signals the workflow that waits on it.
    sig { params(request: Fleet::Contracts::ApprovalRequest, approved: T::Boolean).void }
    def signal_decision(request, approved)
      payload = { "request_id" => request.id, "approved" => approved, "approver" => user.id, "note" => filter(:note) }
      verdict = approved ? "Approved" : "Denied"
      if Fleet::Gateway::Authority.owns?(request.id)
        Fleet::Gateway::Runtime.authority.record_decision(request.run_id, payload)
        flash[:notice] = "#{verdict} #{request.id} as #{user.id}; the decision was recorded for OpenAPPA."
      else
        Runtime.signals.deliver(request.run_id, "approval", payload)
        flash[:notice] = "#{verdict} #{request.id} as #{user.id}; the decision was signaled to the run."
      end
    rescue RunSignals::Undeliverable, Fleet::Gateway::HttpError => e
      flash[:alert] = "Decision not delivered: #{e.message}."
    end

    sig { returns([Fleet::Registry::ApprovalRecord, Fleet::Registry::RunRecord]) }
    def find_approval
      id = params[:id].to_s
      approval = queries.approval(id) or raise NotFound, "unknown approval request #{id}"
      [approval, find_run(approval.request.run_id)]
    end
  end
end

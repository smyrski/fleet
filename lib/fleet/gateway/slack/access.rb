# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/slack/threads"
require "fleet/gateway/slack/approvers"

module Fleet
  module Gateway
    module Slack
      # Who may talk to a run from Slack (design §14): replies and cancels come from the user
      # who started the run or anyone in the plan's `approvals.approvers`; approval buttons
      # work for the request's `approvers`, or for the run's starter when the request names
      # none.
      class Access
        extend T::Sig

        sig { params(store: Registry::Store, approvers: Approvers).void }
        def initialize(store:, approvers:)
          @store = store
          @approvers = approvers
        end

        sig { params(user_id: String, run: Registry::RunRecord).returns(T::Boolean) }
        def may_control?(user_id, run)
          caller_for(run.run_id) == user_id || @approvers.member?(user_id, plan_approvers(run))
        end

        sig { params(user_id: String, request: Contracts::ApprovalRequest).returns(T::Boolean) }
        def may_approve?(user_id, request)
          return caller_for(request.run_id) == user_id if request.approvers.empty?

          @approvers.member?(user_id, request.approvers)
        end

        # A sentence for the refusal: who is allowed instead.
        sig { params(run: Registry::RunRecord).returns(String) }
        def allowed_description(run)
          names = []
          caller = caller_for(run.run_id)
          names << "<@#{caller}>" if caller
          names.concat(plan_approvers(run).map { |entry| entry.start_with?("@") ? entry : "<@#{entry}>" })
          names.empty? ? "nobody" : names.uniq.join(", ")
        end

        private

        sig { params(run_id: String).returns(T.nilable(String)) }
        def caller_for(run_id)
          Control::Slack::Threads.caller_for(@store, run_id)
        end

        sig { params(run: Registry::RunRecord).returns(T::Array[String]) }
        def plan_approvers(run)
          version = @store.find_agent_version(run.agent, bundle_hash: run.bundle_hash)
          version.nil? ? [] : version.plan.approvals.approvers
        end
      end
    end
  end
end

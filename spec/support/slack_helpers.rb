# typed: false
# frozen_string_literal: true

require "fleet/contracts"

# Builders shared by the Slack specs on both sides (control sink, gateway app).
module SlackHelpers
  module_function

  def approval_request(**overrides)
    defaults = {
      id: "apr_1", run_id: "run_1", turn: 3, reason: "roll back <the> deploy & retry",
      call: Fleet::Contracts::ToolCall.new(id: "c1", name: "kubectl__rollout_undo", arguments: { "deploy" => "api" }),
      credential: "k8s-prod", approvers: ["U0APPROVER", "@payments-oncall"], channel: "#payments-oncall",
      expires_at: "2026-10-31T02:00:00Z"
    }
    Fleet::Contracts::ApprovalRequest.new(**defaults, **overrides)
  end

  def thread(channel: "C0123", thread_ts: "1730000000.000100")
    Fleet::Contracts::Conversation.new(type: "slack_thread", channel: channel, thread: thread_ts)
  end
end

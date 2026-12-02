# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/slack/blocks"
require "fleet/control/slack/client"
require "fleet/gateway/authority"
require "fleet/gateway/http_error"
require "fleet/gateway/slack/app"

module Fleet
  module Gateway
    module Slack
      # Block Kit `block_actions` (design §14). An Approve or Deny click becomes a decision
      # carrying the clicker's Slack user id, after the request's `approvers` list admits
      # them and before the request expires; the message is then rewritten to show it. A
      # workflow-raised request's decision is an `approval` signal to its workflow, which
      # records it (`approval.record_decision`); a request the OpenAPPA authority opened
      # (`<run>:appa:<call>`) is recorded in the registry by the gateway
      # (`Authority#record_decision`, a conditional write), where the run's next consult
      # reads it, and then signaled to the workflow that waits on it. Both are idempotent,
      # so a click that reaches two replicas cannot decide twice.
      #
      # View details opens a modal (`views.open`) with the full arguments, the policy
      # decision, the risk and the credential (by name).
      class Interactions
        extend T::Sig

        Payload = T.type_alias { T::Hash[String, T.untyped] }
        Blocks = Control::Slack::Blocks

        sig { params(app: App).void }
        def initialize(app:)
          @app = app
        end

        sig { params(payload: Payload).returns(Outcome) }
        def handle(payload)
          action = Array(payload["actions"]).first
          parsed = action.is_a?(Hash) ? Blocks.parse_action(action["action_id"].to_s) : nil
          act(payload, *parsed) if payload["type"] == "block_actions" && parsed
          Outcome.new(status: 200, body: {})
        end

        private

        sig { params(payload: Payload, verb: String, request_id: String).void }
        def act(payload, verb, request_id)
          return details(payload, request_id) if verb == Blocks::DETAILS

          decide(payload, verb == Blocks::APPROVE, request_id)
        end

        sig { params(payload: Payload, approved: T::Boolean, request_id: String).void }
        def decide(payload, approved, request_id)
          user = payload.dig("user", "id").to_s
          record = @app.store.find_approval(request_id)
          return note(payload, "Unknown approval request `#{request_id}`.") if record.nil?

          request = record.request
          previous = record.decision
          return note(payload, "Request `#{request_id}` was already decided by <@#{previous.approver}>.") if previous
          return refuse(payload, request) unless @app.access.may_approve?(user, request)
          return note(payload, "Request `#{request_id}` expired at #{request.expires_at}.") if expired?(request)

          apply(payload, request, Contracts::ApprovalDecision.new(request_id: request_id, approved: approved,
                                                                  approver: user))
        end

        # Delivers the decision, audits it, and updates the message.
        sig { params(payload: Payload, request: Contracts::ApprovalRequest, decision: Contracts::ApprovalDecision).void }
        def apply(payload, request, decision)
          delivered = deliver(request, decision)
          @app.audit(request.run_id, "slack.approval_decided", decision.approver,
                     { "request_id" => request.id, "approved" => decision.approved, "delivered" => delivered })
          return note(payload, "Run `#{request.run_id}` is no longer running.") unless delivered

          rewrite(payload, request, decision)
        rescue HttpError => e
          # Another replica recorded a different decision between the read and the write.
          note(payload, "Request `#{request.id}` was not decided: #{e.message}.")
        end

        sig { params(request: Contracts::ApprovalRequest, decision: Contracts::ApprovalDecision).returns(T::Boolean) }
        def deliver(request, decision)
          return @app.signal(request.run_id, "approval", decision.to_h) unless Authority.owns?(request.id)

          @app.authority.record_decision(request.run_id, decision.to_h)
          true
        end

        # The workflow applies `on_timeout` itself; a late click is answered, not signaled.
        sig { params(request: Contracts::ApprovalRequest).returns(T::Boolean) }
        def expired?(request)
          Time.parse(request.expires_at) <= Time.parse(@app.now)
        end

        sig { params(payload: Payload, request: Contracts::ApprovalRequest).void }
        def refuse(payload, request)
          allowed = Blocks.approvers(request)
          note(payload, "You are not an approver for `#{request.id}`. Approvers: #{allowed}.")
        end

        # Replaces the buttons with the verdict; a failure here is logged, never fatal.
        sig { params(payload: Payload, request: Contracts::ApprovalRequest, decision: Contracts::ApprovalDecision).void }
        def rewrite(payload, request, decision)
          channel = payload.dig("container", "channel_id") || payload.dig("channel", "id")
          message_ts = payload.dig("container", "message_ts") || payload.dig("message", "ts")
          return unless channel.is_a?(String) && message_ts.is_a?(String)

          @app.client.update_message(channel: channel, message_ts: message_ts,
                                     text: Blocks.decided_text(request, decision),
                                     blocks: Blocks.decided(request, decision))
        rescue Control::Slack::Client::Error => e
          @app.logger.warn("slack approval message update failed request_id=#{request.id} error=#{e.message}")
        end

        # Opens the details modal for whoever clicked; Slack's `trigger_id` is valid for three
        # seconds, so nothing slow happens first. A failure is logged, never fatal.
        sig { params(payload: Payload, request_id: String).void }
        def details(payload, request_id)
          record = @app.store.find_approval(request_id)
          return note(payload, "Unknown approval request `#{request_id}`.") if record.nil?

          trigger = payload["trigger_id"]
          return unless trigger.is_a?(String) && !trigger.empty?

          request = record.request
          view = Blocks.details(request, policy: policy(request), risk: risk(request))
          @app.client.open_view(trigger_id: trigger, view: view)
        rescue Control::Slack::Client::Error => e
          @app.logger.warn("slack approval details failed request_id=#{request_id} error=#{e.message}")
        end

        # The decision that asked for the approval: on the call's own record for a
        # workflow-raised request (its idempotency key is the request id), OpenAPPA's
        # requirement for one the authority opened.
        sig { params(request: Contracts::ApprovalRequest).returns(T.nilable(Contracts::PolicyDecision)) }
        def policy(request)
          recorded = @app.store.find_tool_call(request.id)&.decision
          return recorded if recorded || !Authority.owns?(request.id)

          Contracts::PolicyDecision.new(action: "require_approval", source: "appa", reason: request.reason)
        end

        sig { params(request: Contracts::ApprovalRequest).returns(T.nilable(String)) }
        def risk(request)
          run = @app.store.get_run(request.run_id)
          plan = run && @app.store.find_agent_version(run.agent, bundle_hash: run.bundle_hash)&.plan
          plan&.tools&.find { |t| t.name == request.call.name }&.risk
        end

        sig { params(payload: Payload, text: String).void }
        def note(payload, text)
          channel = payload.dig("container", "channel_id") || payload.dig("channel", "id")
          return unless channel.is_a?(String)

          thread = payload.dig("container", "thread_ts") || payload.dig("message", "thread_ts")
          @app.ephemeral(channel, payload.dig("user", "id").to_s, text, thread: thread.is_a?(String) ? thread : nil)
        end
      end
    end
  end
end

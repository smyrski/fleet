# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/contracts"

module Fleet
  module Control
    module Slack
      # Block Kit layouts for approvals (design §14). The Approve, Deny and View details
      # buttons carry the request id in their `action_id` (`approve:<id>`, `deny:<id>`,
      # `details:<id>`), which is all the gateway needs to turn a click into a decision or
      # open the details modal.
      #
      # Argument values under secret-looking keys (`token`, `password`, ...) are shown as
      # `[redacted]` in the message and the modal; credentials appear by name only.
      module Blocks
        extend T::Sig

        Block = T.type_alias { T::Hash[String, T.untyped] }

        ACTION_BLOCK_ID = "fleet_approval"
        DETAILS_CALLBACK_ID = "fleet_approval_details"
        APPROVE = "approve"
        DENY = "deny"
        DETAILS = "details"
        VERBS = T.let([APPROVE, DENY, DETAILS].freeze, T::Array[String])
        MAX_ARGUMENTS_CHARS = 1500
        # A section's text is at most 3000 characters; the modal splits the arguments into
        # chunks below that, and stops after MAX_DETAIL_CHUNKS (a modal holds 100 blocks).
        DETAIL_CHUNK_CHARS = 2800
        MAX_DETAIL_CHUNKS = 40
        SECRET_KEY = /pass(word|wd)?|secret|token|api[_-]?key|authorization|private[_-]?key|credential/i
        REDACTED = "[redacted]"

        # Splits an action id into [verb, request id] (verb approve, deny or details); nil for
        # foreign actions.
        sig { params(action_id: String).returns(T.nilable([String, String])) }
        def self.parse_action(action_id)
          verb, request_id = action_id.split(":", 2)
          return nil if verb.nil? || request_id.nil? || request_id.empty? || !VERBS.include?(verb)

          [verb, request_id]
        end

        sig { params(request: Contracts::ApprovalRequest).returns(String) }
        def self.approval_text(request)
          "Approval requested: #{request.call.name} for run #{request.run_id} (#{request.id})"
        end

        sig { params(request: Contracts::ApprovalRequest).returns(T::Array[Block]) }
        def self.approval(request)
          [
            section("*Approval requested*\n#{escape(request.reason)}"),
            fields(request),
            *taint(request),
            section("*Arguments*\n```#{arguments(request.call.arguments)}```"),
            { "type" => "actions", "block_id" => ACTION_BLOCK_ID,
              "elements" => [button("Approve", "#{APPROVE}:#{request.id}", "primary"),
                             button("Deny", "#{DENY}:#{request.id}", "danger"),
                             button("View details", "#{DETAILS}:#{request.id}")] },
            context("Request `#{request.id}` expires #{request.expires_at}. Approvers: #{approvers(request)}")
          ]
        end

        # The same message after a decision: no buttons, a line naming who decided.
        sig { params(request: Contracts::ApprovalRequest, decision: Contracts::ApprovalDecision).returns(T::Array[Block]) }
        def self.decided(request, decision)
          verdict = decision.approved ? "Approved" : "Denied"
          note = decision.note
          suffix = note ? " (#{escape(note)})" : ""
          blocks = approval(request).reject { |block| block["type"] == "actions" }
          blocks[-1] = context("*#{verdict}* by #{mention(decision.approver)}#{suffix}. Request `#{request.id}`.")
          blocks
        end

        sig { params(request: Contracts::ApprovalRequest, decision: Contracts::ApprovalDecision).returns(String) }
        def self.decided_text(request, decision)
          "#{decision.approved ? 'Approved' : 'Denied'} by #{decision.approver}: #{request.call.name} (#{request.id})"
        end

        # The "View details" modal (`views.open`): the full arguments, the policy decision
        # that asked for the approval, the tool's risk, and the credential the call will use.
        sig do
          params(request: Contracts::ApprovalRequest, policy: T.nilable(Contracts::PolicyDecision),
                 risk: T.nilable(String)).returns(Block)
        end
        def self.details(request, policy:, risk:)
          { "type" => "modal", "callback_id" => DETAILS_CALLBACK_ID, "private_metadata" => request.id,
            "title" => plain("Approval details"), "close" => plain("Close"),
            "blocks" => [
              section("*#{escape(request.call.name)}* for run `#{request.run_id}` (turn #{request.turn})"),
              detail_fields(request, risk),
              section("*Policy decision*\n#{policy_text(policy)}"),
              section("*Reason*\n#{escape(request.reason)}"),
              *taint(request),
              *argument_sections(request.call.arguments),
              context("Request `#{request.id}` expires #{request.expires_at}. Approvers: #{approvers(request)}")
            ] }
        end

        sig { params(arguments: T::Hash[String, T.untyped], max: Integer).returns(String) }
        def self.arguments(arguments, max: MAX_ARGUMENTS_CHARS)
          json = JSON.pretty_generate(redact(arguments))
          json.length > max ? "#{json[0, max]}\n… (truncated, #{json.length} chars)" : json
        end

        # The value with every entry under a secret-looking key replaced by `[redacted]`.
        sig { params(value: T.untyped).returns(T.untyped) }
        def self.redact(value)
          case value
          when Hash then value.to_h { |k, v| [k, k.to_s.match?(SECRET_KEY) ? REDACTED : redact(v)] }
          when Array then value.map { |v| redact(v) }
          else value
          end
        end

        # Why a call escalated for taint (design §16): the untrusted inputs the run read
        # before it. None for a call taint played no part in.
        sig { params(request: Contracts::ApprovalRequest).returns(T::Array[Block]) }
        def self.taint(request)
          return [] if request.tainted_by.empty?

          inputs = request.tainted_by.map { |source| "• `#{escape(source).delete('`')}`" }.join("\n")
          [section("*Escalated: the run read untrusted input before this call*\n#{inputs}")]
        end

        sig { params(request: Contracts::ApprovalRequest).returns(Block) }
        def self.fields(request)
          field_section([["Tool", "`#{request.call.name}`"], ["Run", "`#{request.run_id}` (turn #{request.turn})"],
                         ["Credential", credential(request)]])
        end

        sig { params(request: Contracts::ApprovalRequest).returns(String) }
        def self.credential(request)
          request.credential ? "`#{request.credential}`" : "none"
        end

        sig { params(request: Contracts::ApprovalRequest).returns(String) }
        def self.approvers(request)
          return "anyone who started the run" if request.approvers.empty?

          request.approvers.map { |entry| mention(entry) }.join(", ")
        end

        # Slack user ids become mentions; group handles and other names stay literal.
        sig { params(entry: String).returns(String) }
        def self.mention(entry)
          entry.match?(/\A[UW][A-Z0-9]+\z/) ? "<@#{entry}>" : escape(entry)
        end

        sig { params(text: String).returns(String) }
        def self.escape(text)
          text.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
        end

        sig { params(text: String).returns(Block) }
        def self.section(text)
          { "type" => "section", "text" => { "type" => "mrkdwn", "text" => text } }
        end

        sig { params(text: String).returns(Block) }
        def self.context(text)
          { "type" => "context", "elements" => [{ "type" => "mrkdwn", "text" => text }] }
        end

        sig { params(text: String).returns(Block) }
        def self.plain(text)
          { "type" => "plain_text", "text" => text }
        end

        sig { params(label: String, action_id: String, style: T.nilable(String)).returns(Block) }
        def self.button(label, action_id, style = nil)
          { "type" => "button", "text" => plain(label), "action_id" => action_id, "value" => action_id,
            "style" => style }.compact
        end

        sig { params(pairs: T::Array[[String, String]]).returns(Block) }
        def self.field_section(pairs)
          { "type" => "section",
            "fields" => pairs.map { |label, value| { "type" => "mrkdwn", "text" => "*#{label}*\n#{value}" } } }
        end

        sig { params(request: Contracts::ApprovalRequest, risk: T.nilable(String)).returns(Block) }
        def self.detail_fields(request, risk)
          field_section([["Risk", risk ? "`#{risk}`" : "unknown"], ["Credential", credential(request)]])
        end

        sig { params(policy: T.nilable(Contracts::PolicyDecision)).returns(String) }
        def self.policy_text(policy)
          return "not recorded" if policy.nil?

          reason = policy.reason.empty? ? "" : ": #{escape(policy.reason)}"
          "`#{policy.action}` (#{policy.source})#{reason}"
        end

        # The complete arguments (redacted) as code sections of at most DETAIL_CHUNK_CHARS.
        sig { params(arguments: T::Hash[String, T.untyped]).returns(T::Array[Block]) }
        def self.argument_sections(arguments)
          json = JSON.pretty_generate(redact(arguments))
          chunks = json.scan(/.{1,#{DETAIL_CHUNK_CHARS}}/m)
          shown = chunks.first(MAX_DETAIL_CHUNKS).each_with_index.map do |chunk, index|
            section("#{"*Arguments*\n" if index.zero?}```#{chunk}```")
          end
          return shown if chunks.size <= MAX_DETAIL_CHUNKS

          shown << context("… #{json.length - (MAX_DETAIL_CHUNKS * DETAIL_CHUNK_CHARS)} more characters not shown")
        end
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "json"
require "fleet/workflows/subagent_payloads"

module Fleet
  module Workflows
    # What the parent model reads about its children (design §12): a handle for a child
    # started without waiting, and each collected child's `finish` payload with its summary
    # capped, never its transcript. Both pass the parent's OpenAPPA tool_result first.
    module SubagentReplies
      extend T::Sig

      Handle = Payloads::SubagentHandle
      LIMIT_BYTES = 8_192 # of each child's summary

      sig { params(handle: Handle).returns(String) }
      def self.started(handle)
        JSON.generate({ "run_id" => handle.run_id, "agent" => handle.agent, "status" => Handle::RUNNING,
                        "max_usd_micros" => handle.reserved_usd_micros,
                        "note" => "Call await_subagents to collect its answer." })
      end

      # One child's answer as an object, several as a list.
      sig { params(handles: T::Array[Handle]).returns(String) }
      def self.answers(handles)
        replies = handles.map do |h|
          out = T.must(h.outcome)
          { "run_id" => h.run_id, "agent" => h.agent, "status" => out.status, "summary" => capped(out.summary),
            "actions_taken" => out.actions_taken, "spend_usd_micros" => out.spend_usd_micros,
            "error" => h.error }.compact
        end
        JSON.generate(replies.size == 1 ? replies.first : replies)
      end

      sig { params(text: String).returns(String) }
      def self.capped(text)
        return text if text.bytesize <= LIMIT_BYTES

        "#{text.byteslice(0, LIMIT_BYTES).to_s.scrub('')} [truncated]"
      end
    end
  end
end

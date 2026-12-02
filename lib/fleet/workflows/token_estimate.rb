# typed: strict
# frozen_string_literal: true

require "json"
require "fleet/contracts"
require "fleet/workflows/payloads"

module Fleet
  module Workflows
    # A cheap, deterministic token estimate (design §11.3): characters divided by four,
    # with tool calls and tool schemas counted as their JSON. The loop keeps a running
    # estimate of the current epoch from this; the brain corrects it with the provider's
    # real usage after every call.
    module TokenEstimate
      extend T::Sig

      CHARS_PER_TOKEN = 4

      # Integer ceiling division: token counts never go through floats.
      sig { params(text: String).returns(Integer) }
      def self.text(text)
        (text.length + CHARS_PER_TOKEN - 1) / CHARS_PER_TOKEN
      end

      sig { params(calls: T::Array[Contracts::ToolCall]).returns(Integer) }
      def self.calls(calls)
        return 0 if calls.empty?

        text(JSON.generate(calls.map(&:to_h)))
      end

      # Tool definitions as the provider sees them: name, description and schema.
      sig { params(schemas: T::Array[Contracts::ToolSchema]).returns(Integer) }
      def self.tools(schemas)
        return 0 if schemas.empty?

        text(JSON.generate(schemas.map { |s| [s.name, s.description, s.input_schema] }))
      end

      sig { params(entry: Payloads::TranscriptEntry).returns(Integer) }
      def self.entry(entry)
        text(entry.content) + calls(entry.tool_calls)
      end
    end
  end
end

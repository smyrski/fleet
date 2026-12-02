# typed: strict
# frozen_string_literal: true

require "json"
require "fleet/contracts"

module Fleet
  module Workflows
    # Guardrail from design §13: the same tool with the same arguments three times in a row,
    # or a cycle of length 2..4 repeated twice, halts the run. Works on fingerprints so the
    # workflow state stays small.
    module LoopDetector
      extend T::Sig

      REPEAT_LIMIT = 3
      MAX_CYCLE = 4
      WINDOW = T.let(MAX_CYCLE * 2, Integer)

      sig { params(call: Contracts::ToolCall).returns(String) }
      def self.fingerprint(call)
        "#{call.name}:#{JSON.generate(canonical(call.arguments))}"
      end

      # Returns a diagnostic when the recent fingerprints show a loop, nil otherwise.
      sig { params(recent: T::Array[String]).returns(T.nilable(String)) }
      def self.detect(recent)
        tail = recent.last(REPEAT_LIMIT)
        if tail.size == REPEAT_LIMIT && tail.uniq.size == 1
          return "loop detected: #{T.must(tail.first)} called #{REPEAT_LIMIT} times in a row"
        end

        (2..MAX_CYCLE).each do |len|
          next if recent.size < len * 2

          window = recent.last(len * 2)
          first = T.must(window[0, len])
          second = T.must(window[len, len])
          return "loop detected: cycle of #{len} tool calls repeated twice (#{first.join(' -> ')})" if first == second
        end
        nil
      end

      sig { params(value: T.untyped).returns(T.untyped) }
      def self.canonical(value)
        case value
        when Hash then value.sort_by { |k, _| k.to_s }.to_h { |k, v| [k.to_s, canonical(v)] }
        when Array then value.map { |v| canonical(v) }
        else value
        end
      end
    end
  end
end

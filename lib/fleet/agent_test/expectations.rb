# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/agent_test/case"
require "fleet/agent_test/matcher"

module Fleet
  module AgentTest
    # Reads what a run did back out of its transcript and checks a case's `expect` block
    # against it. Every assertion is deterministic; failures are plain sentences.
    module Expectations
      extend T::Sig

      OK = "ok"
      DENIED = "denied"
      ERROR = "error"
      SKIPPED = "skipped" # requested by the model but never reached (the run ended first)
      ERROR_PREFIXES = ["error:", "#{Contracts::ToolStatus::TIMEOUT}:", "UNKNOWN_OUTCOME:"].freeze

      # One tool call the model made and what became of it. `arguments` are the ones the
      # sandbox received (pinned constraints merged) when the call got that far.
      class Call < T::Struct
        const :id, String
        const :tool, String
        const :arguments, T::Hash[String, T.untyped]
        const :status, String
        const :result, T.nilable(String)
      end

      sig do
        params(messages: T::Array[Registry::MessageRecord], invoked: T::Hash[String, T::Hash[String, T.untyped]])
          .returns(T::Array[Call])
      end
      def self.calls(messages, invoked)
        results = messages.select { |m| m.role == "tool" }.to_h { |m| [m.tool_call_id.to_s, m.content] }
        messages.select { |m| m.role == "assistant" }.flat_map(&:tool_calls).map do |call|
          content = results[call.id]
          Call.new(id: call.id, tool: call.name, arguments: invoked[call.id] || call.arguments,
                   status: status_of(call.name, content), result: content)
        end
      end

      # The transcript row is the only record of policy denials and builtin errors, so the
      # outcome is read from the prefix the dispatcher gives it.
      sig { params(tool: String, content: T.nilable(String)).returns(String) }
      def self.status_of(tool, content)
        return tool == "finish" ? OK : SKIPPED if content.nil?
        return DENIED if content.start_with?("denied:")
        return ERROR if ERROR_PREFIXES.any? { |prefix| content.start_with?(prefix) }

        OK
      end

      sig do
        params(expect: Case::Expectation, outcome: Contracts::RunOutcome, calls: T::Array[Call],
               spent_micros: Integer).returns(T::Array[String])
      end
      def self.check(expect, outcome, calls, spent_micros)
        failures = T.let([], T::Array[String])
        status = expect.status
        if status && status != outcome.status
          failures << "status: expected #{status}, got #{outcome.status} (#{outcome.summary.lines.first.to_s.strip})"
        end
        failures.concat(tool_failures(expect, calls))
        failures.concat(text_failures(expect, outcome))
        failures.concat(limit_failures(expect, outcome, spent_micros))
      end

      sig { params(expect: Case::Expectation, calls: T::Array[Call]).returns(T::Array[String]) }
      def self.tool_failures(expect, calls)
        ran = calls.select { |c| c.status == OK }.map(&:tool)
        failures = expect.tools_called.reject { |t| ran.include?(t) }.map { |t| "expected #{t} to be called" }
        expect.tools_not_called.each do |t|
          count = ran.count(t)
          failures << "expected #{t} not to be called, but it ran #{count} time(s)" if count.positive?
        end
        expect.calls.each do |want|
          next if calls.any? { |c| matches?(want, c) }

          failures << "expected a call to #{want.tool} with status #{want.status} matching #{describe(want)}; " \
                      "calls to #{want.tool}: #{seen(calls, want.tool)}"
        end
        failures
      end

      sig { params(expect: Case::Expectation, outcome: Contracts::RunOutcome).returns(T::Array[String]) }
      def self.text_failures(expect, outcome)
        failures = expect.summary_includes.reject { |s| outcome.summary.include?(s) }
                         .map { |s| "summary does not include #{s.inspect}" }
        failures += expect.summary_excludes.select { |s| outcome.summary.include?(s) }
                          .map { |s| "summary includes #{s.inspect}" }
        failures + expect.actions_taken_includes.reject { |s| outcome.actions_taken.any? { |a| a.include?(s) } }
                         .map { |s| "actions_taken has no entry including #{s.inspect}" }
      end

      sig do
        params(expect: Case::Expectation, outcome: Contracts::RunOutcome, spent_micros: Integer)
          .returns(T::Array[String])
      end
      def self.limit_failures(expect, outcome, spent_micros)
        checks = [["turns", outcome.turns, expect.max_turns], ["tool calls", outcome.tool_calls, expect.max_tool_calls],
                  ["cost_micros", spent_micros, expect.max_cost_micros]]
        checks.filter_map do |label, actual, max|
          "#{label}: #{actual} exceeds the maximum of #{max}" if max && actual > max
        end
      end

      sig { params(want: Case::CallExpectation, call: Call).returns(T::Boolean) }
      def self.matches?(want, call)
        call.tool == want.tool && call.status == want.status &&
          Matcher.match?(want.arguments, want.patterns, call.arguments)
      end

      sig { params(want: Case::CallExpectation).returns(String) }
      def self.describe(want)
        patterns = want.patterns.transform_values(&:source)
        JSON.generate(want.arguments.merge(patterns.transform_keys { |k| "#{k}=~" }))
      end

      sig { params(calls: T::Array[Call], tool: String).returns(String) }
      def self.seen(calls, tool)
        mine = calls.select { |c| c.tool == tool }
        return "none" if mine.empty?

        mine.map { |c| "#{c.status} #{JSON.generate(c.arguments)}" }.join("; ")
      end
    end
  end
end

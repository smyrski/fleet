# typed: strict
# frozen_string_literal: true

require "json"
require "stringio"
require "sorbet-runtime"
require "fleet/agent_test/eval"
require "fleet/cli/harness"

module Fleet
  module CLI
    # What `fleet eval` prints: one line per case with the candidate's measures beside the
    # recorded baseline and the rubric score, then its failures and the judge's verdicts;
    # or the same as JSON.
    class EvalReport
      extend T::Sig

      Result = AgentTest::Eval::CaseResult

      sig do
        params(agent: Contracts::AgentRef, bundle_hash: String, eval_id: String, mode: String,
               min_score: T.nilable(Integer)).void
      end
      def initialize(agent:, bundle_hash:, eval_id:, mode:, min_score:)
        @agent = agent
        @bundle_hash = bundle_hash
        @eval_id = eval_id
        @mode = mode
        @min_score = min_score
      end

      # A case passes on its assertions and, with --min-score, a rubric score at least that.
      sig { params(result: Result).returns(T::Boolean) }
      def ok?(result)
        min = @min_score
        score = result.score_bps
        result.passed && (min.nil? || score.nil? || score >= min * 100)
      end

      sig { params(out: T.any(IO, StringIO), results: T::Array[Result]).void }
      def json(out, results)
        out.puts JSON.pretty_generate(
          "agent" => @agent.to_s, "bundle_hash" => @bundle_hash, "eval_id" => @eval_id, "mode" => @mode,
          "passed" => results.all? { |r| ok?(r) },
          "cases" => results.map { |r| r.to_h.merge("deltas" => r.deltas) }
        )
      end

      sig { params(out: T.any(IO, StringIO), results: T::Array[Result]).void }
      def text(out, results)
        results.each do |r|
          out.puts line(r)
          details(r).each { |d| out.puts "     #{d}" }
        end
        out.puts "#{results.size} case(s), #{results.count { |r| !ok?(r) }} failed; " \
                 "eval #{@eval_id} of #{@bundle_hash} (#{@mode})"
      end

      private

      sig { params(result: Result).returns(String) }
      def line(result)
        parts = [measures(result.status, result.turns, result.tool_calls, result.cost_micros)]
        base = result.baseline
        unless base.empty?
          parts << "baseline #{measures(base['status'], base['turns'], base['tool_calls'], base['cost_micros'])}"
        end
        parts << "score #{result.score_bps.to_i / 100}%" if result.score_bps
        parts << "#{result.unreplayed} unreplayed" if result.unreplayed.positive?
        "#{ok?(result) ? 'PASS' : 'FAIL'} #{result.name} (#{parts.join('; ')})"
      end

      sig { params(result: Result).returns(T::Array[String]) }
      def details(result)
        lines = result.failures.map { |f| "- #{f}" }
        lines << "judge: #{result.judge_error}" if result.judge_error
        lines + result.verdicts.map do |v|
          reason = v.reason.empty? ? "" : " (#{v.reason})"
          "#{v.pass ? 'pass' : 'fail'} #{v.criterion}. #{v.text}#{reason}"
        end
      end

      sig { params(status: T.untyped, turns: T.untyped, tool_calls: T.untyped, cost: T.untyped).returns(String) }
      def measures(status, turns, tool_calls, cost)
        "#{status || 'no outcome'}, #{turns.to_i} turns, #{tool_calls.to_i} tool calls, #{Harness.dollars(cost.to_i)}"
      end
    end
  end
end

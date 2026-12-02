# typed: strict
# frozen_string_literal: true

require "securerandom"
require "time"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/agent_test/case"
require "fleet/agent_test/judge"
require "fleet/agent_test/runner"

module Fleet
  module AgentTest
    # Replay evals (design §15): each recorded case (`fleet record`) runs against a
    # candidate version through the Runner and is scored three ways. Its deterministic
    # assertions decide `passed`; the judge grades the outcome against the case's rubric
    # (`score_bps`); and the run's status, turns, tool calls and cost are set against the
    # recorded `baseline`.
    #
    # In `replay` mode the model's turns are the recorded ones, so what changes is the
    # candidate's prompt-independent behavior: policy, tools, budgets. In `live` mode the
    # model is called for real (or through a fake the caller scripted) and only tool
    # results are replayed; a call the recording has no result for gets an error result
    # and is counted in `unreplayed`, not failed.
    class Eval
      extend T::Sig

      REPLAY = "replay"
      LIVE = "live"
      MODES = T.let([REPLAY, LIVE].freeze, T::Array[String])

      class CaseResult < T::Struct
        extend T::Sig
        include Contracts::Serializable

        const :name, String
        const :run_id, String
        const :passed, T::Boolean
        const :failures, T::Array[String], default: []
        const :status, T.nilable(String), default: nil
        const :turns, Integer, default: 0
        const :tool_calls, Integer, default: 0
        const :cost_micros, Integer, default: 0
        const :unreplayed, Integer, default: 0
        const :score_bps, T.nilable(Integer), default: nil
        const :verdicts, T::Array[Judge::Verdict], default: []
        const :judge_error, T.nilable(String), default: nil
        const :baseline, T::Hash[String, T.untyped], default: {}

        # Candidate minus baseline for each measure the baseline has.
        sig { returns(T::Hash[String, Integer]) }
        def deltas
          { "turns" => turns, "tool_calls" => tool_calls, "cost_micros" => cost_micros }.filter_map do |key, value|
            recorded = baseline[key]
            [key, value - recorded] if recorded.is_a?(Integer)
          end.to_h
        end
      end

      sig { returns(String) }
      attr_reader :eval_id

      sig do
        params(runner: Runner, judge: T.nilable(Judge), mode: String, eval_id: String,
               clock: T.proc.returns(String)).void
      end
      def initialize(runner:, judge:, mode: REPLAY, eval_id: "eval_#{SecureRandom.hex(8)}",
                     clock: -> { Time.now.utc.iso8601 })
        raise ArgumentError, "mode must be one of #{MODES.join(', ')}" unless MODES.include?(mode)

        @runner = runner
        @judge = judge
        @mode = mode
        @eval_id = eval_id
        @clock = clock
      end

      sig { params(test_case: Case).returns(CaseResult) }
      def run(test_case)
        result = @runner.run(test_case)
        outcome = result.outcome
        score = judge(test_case, outcome)
        CaseResult.new(
          name: test_case.name, run_id: result.run_id, passed: result.passed?, failures: result.failures,
          status: outcome&.status, turns: outcome&.turns || 0, tool_calls: outcome&.tool_calls || 0,
          cost_micros: result.spent_micros, unreplayed: result.unreplayed, score_bps: score&.score_bps,
          verdicts: score&.verdicts || [], judge_error: score&.error, baseline: test_case.baseline
        )
      end

      # The registry row for one case of this eval against `bundle_hash`.
      sig do
        params(result: CaseResult, agent: Contracts::AgentRef, bundle_hash: String).returns(Registry::EvalResultRecord)
      end
      def record(result, agent:, bundle_hash:)
        source = result.baseline["run_id"]
        Registry::EvalResultRecord.new(
          eval_id: @eval_id, agent: agent, bundle_hash: bundle_hash, case_name: result.name, mode: @mode,
          run_id: result.run_id, source_run_id: source.is_a?(String) ? source : nil, passed: result.passed,
          score_bps: result.score_bps, status: result.status, turns: result.turns, tool_calls: result.tool_calls,
          cost_usd_micros: result.cost_micros, baseline: result.baseline, failures: result.failures,
          judge: result.verdicts.map(&:to_h), created_at: @clock.call
        )
      end

      private

      # The rubric score, when the case has a rubric, a judge and an outcome to grade.
      sig { params(test_case: Case, outcome: T.nilable(Contracts::RunOutcome)).returns(T.nilable(Judge::Score)) }
      def judge(test_case, outcome)
        judge = @judge
        return nil if test_case.rubric.empty? || judge.nil? || outcome.nil?

        judge.score(test_case.rubric, outcome)
      end
    end
  end
end

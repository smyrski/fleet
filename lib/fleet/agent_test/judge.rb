# typed: strict
# frozen_string_literal: true

require "json"
require "ruby_llm"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/brain/model_router"

module Fleet
  module AgentTest
    # The judge model of `fleet eval` (design §15 "rubric-graded checks on the summary
    # performed by a judge model"): one completion through the platform router that grades
    # a run's outcome against a case's rubric, criterion by criterion. The score is the
    # share of criteria passed, in integer basis points. Rubric scores are reported as a
    # trend and gate nothing unless `fleet eval --min-score` asks them to.
    #
    # The system prompt starts with MARKER, so a fake-LLM script answers the judge with a
    # response matching `contains: fleet-judge`.
    class Judge
      extend T::Sig

      MARKER = "fleet-judge"
      DEFAULT_MODEL = "default-fast"
      MODEL_ENV = "FLEET_JUDGE_MODEL"
      FULL_BPS = 10_000
      MAX_OUTPUT_TOKENS = 1024

      SYSTEM = T.let(<<~PROMPT.freeze, String)
        #{MARKER}: you grade the outcome of an automated agent run against a rubric.
        For every numbered criterion decide whether the outcome meets it. Judge only what the
        outcome states; do not assume work that is not described. Reply with JSON only, in
        exactly this shape: {"verdicts":[{"criterion":1,"pass":true,"reason":"one sentence"}]}
      PROMPT

      class Verdict < T::Struct
        include Contracts::Serializable

        const :criterion, Integer # 1-based index into the rubric
        const :text, String
        const :pass, T::Boolean
        const :reason, String, default: ""
      end

      class Score < T::Struct
        include Contracts::Serializable

        const :score_bps, Integer
        const :verdicts, T::Array[Verdict], default: []
        const :error, T.nilable(String), default: nil
      end

      # The judge alias: FLEET_JUDGE_MODEL, or the platform's fast alias.
      sig { params(env: T::Hash[String, T.nilable(String)]).returns(String) }
      def self.model_from_env(env)
        value = env[MODEL_ENV].to_s.strip
        value.empty? ? DEFAULT_MODEL : value
      end

      sig { returns(String) }
      attr_reader :model

      sig { params(router: Brain::ModelRouter, model: String).void }
      def initialize(router:, model: DEFAULT_MODEL)
        @router = router
        @model = model
      end

      sig { params(rubric: T::Array[String], outcome: Contracts::RunOutcome).returns(Score) }
      def score(rubric, outcome)
        spec = Contracts::ModelSpec.new(primary: @model,
                                        params: Contracts::ModelParams.new(max_output_tokens: MAX_OUTPUT_TOKENS))
        messages = [RubyLLM::Message.new(role: :system, content: SYSTEM),
                    RubyLLM::Message.new(role: :user, content: prompt(rubric, outcome))]
        reply = @router.complete(spec: spec) { |_markers| Brain::ModelRouter::Request.new(messages: messages, tools: {}) }
        grade(rubric, reply.message.content.to_s)
      rescue Brain::ModelRouter::RoutingError => e
        Score.new(score_bps: 0, error: "judge model failed: #{e.message}")
      end

      # Verdicts for every criterion (one the reply leaves out fails) and the score.
      sig { params(rubric: T::Array[String], text: String).returns(Score) }
      def grade(rubric, text)
        answers = verdicts(text)
        return Score.new(score_bps: 0, error: "judge reply is not the expected JSON: #{text[0, 200]}") if answers.nil?

        graded = rubric.each_with_index.map do |criterion, i|
          answer = answers.find { |a| a["criterion"] == i + 1 } || {}
          Verdict.new(criterion: i + 1, text: criterion, pass: answer["pass"] == true,
                      reason: answer["reason"].to_s)
        end
        Score.new(score_bps: rubric.empty? ? 0 : graded.count(&:pass) * FULL_BPS / rubric.size, verdicts: graded)
      end

      private

      sig { params(rubric: T::Array[String], outcome: Contracts::RunOutcome).returns(String) }
      def prompt(rubric, outcome)
        actions = outcome.actions_taken.empty? ? "none" : outcome.actions_taken.map { |a| "- #{a}" }.join("\n")
        criteria = rubric.each_with_index.map { |c, i| "#{i + 1}. #{c}" }.join("\n")
        "Run status: #{outcome.status}\n\nSummary:\n#{outcome.summary}\n\nActions taken:\n#{actions}\n\n" \
          "Rubric:\n#{criteria}"
      end

      # The `verdicts` list of the first JSON object in the reply, or nil.
      sig { params(text: String).returns(T.nilable(T::Array[T::Hash[String, T.untyped]])) }
      def verdicts(text)
        first = text.index("{")
        last = text.rindex("}")
        return nil if first.nil? || last.nil?

        list = JSON.parse(text[first..last].to_s)["verdicts"]
        list.is_a?(Array) ? list.grep(Hash) : nil
      rescue JSON::ParserError
        nil
      end
    end
  end
end

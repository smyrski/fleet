# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/findings"
require "fleet/workflows/commands"
require "fleet/workflows/results"
require "fleet/workflows/state"
require "fleet/workflows/subagents"

module Fleet
  module Workflows
    # Builtin tools (design §9.5). Validation happens here; `finish` resolves in the
    # workflow, `spawn_subagent` and `await_subagents` go to Subagents, the rest map to one
    # activity each.
    class Builtins
      extend T::Sig

      NAMES = %w[finish ask_human post_message load_skill read_more remember recall report_findings spawn_subagent
                 await_subagents].freeze
      MODEL_STATUSES = T.let([Contracts::RunStatus::SUCCEEDED, Contracts::RunStatus::FAILED].freeze, T::Array[String])
      QUIET_NOTE = "recorded in the transcript; a subagent does not post to the conversation"

      sig { params(input: Contracts::RunInput, state: State, subagents: Subagents).void }
      def initialize(input, state, subagents)
        @input = input
        @state = state
        @subagents = subagents
      end

      # Classifies the current builtin call: completes it synchronously (NEXT) or moves the
      # state to the phase that produces its command (STOP).
      sig { params(call: Contracts::ToolCall).returns(Symbol) }
      def classify(call)
        args = call.arguments
        case call.name
        when "finish" then finish(call)
        when "ask_human" then wait_phase(args["question"], Phase::ASK_HUMAN, "ask_human needs a question") { |q| @state.question = q }
        when "post_message" then post_message(args["text"])
        when "load_skill" then load_skill(args["name"].to_s)
        when "read_more" then wait_phase(args["ref"], Phase::TOOL_BUILTIN, "read_more needs a ref")
        when "remember", "recall" then wait_phase(args["key"], Phase::TOOL_BUILTIN, "#{call.name} needs a key")
        when "report_findings" then report_findings(args)
        when Subagents::SPAWN then @subagents.spawn!(call)
        when Subagents::AWAIT then @subagents.await!(call)
        else immediate("error: unknown builtin #{call.name.inspect}")
        end
      end

      sig { returns(Commands::Any) }
      def command
        call = Results.current_call(@state)
        args = call.arguments
        case call.name
        when "post_message" then Commands::Notify.new(input: notify_input("message", args["text"].to_s,
                                                                          "#{@state.turn}:#{call.id}"))
        when "load_skill" then Commands::LoadSkill.new(input: load_skill_input(args["name"].to_s))
        when "read_more"
          Commands::ReadMore.new(input: Payloads::ReadMoreInput.new(run_id: @input.run_id, ref: args["ref"].to_s,
                                                                    offset: args.fetch("offset", 0).to_i))
        when "report_findings" then findings_command(call)
        else memory_command(call.name, args)
        end
      end

      sig { returns(Commands::WaitHuman) }
      def wait_human_command
        call = Results.current_call(@state)
        question = @state.question.to_s
        Commands::WaitHuman.new(question: question, call_id: call.id,
                                notify: notify_input("question", question, "#{@state.turn}:#{call.id}"))
      end

      sig { params(kind: String, text: String, key: String).returns(Payloads::NotifyMessageInput) }
      def notify_input(kind, text, key)
        Payloads::NotifyMessageInput.new(
          run_id: @input.run_id, kind: kind, text: text, conversation: @input.trigger.conversation,
          channel: @input.plan.output_channel, idempotency_key: "#{@input.run_id}:notify:#{key}"
        )
      end

      private

      sig { params(name: String).returns(Payloads::LoadSkillInput) }
      def load_skill_input(name)
        skill = T.must(@input.plan.skills.find { |s| s.name == name })
        Payloads::LoadSkillInput.new(run_id: @input.run_id, bundle_uri: @input.bundle_uri, skill: skill)
      end

      sig { params(name: String, args: T::Hash[String, T.untyped]).returns(Commands::Memory) }
      def memory_command(name, args)
        op = name == "remember" ? "set" : "get"
        Commands::Memory.new(input: Payloads::MemoryInput.new(
          run_id: @input.run_id, agent: @input.plan.agent, op: op, key: args["key"].to_s,
          value: op == "set" ? args["value"].to_s : nil
        ))
      end

      # A malformed report goes back to the model with every problem listed; a valid one is
      # the run's current findings from now on (the write-up reads them) and is stored by
      # findings.record.
      sig { params(args: T::Hash[String, T.untyped]).returns(Symbol) }
      def report_findings(args)
        @state.findings = Findings.normalize(args)
        @state.phase = Phase::TOOL_BUILTIN
        Results::STOP
      rescue Findings::Invalid => e
        immediate("error: findings not recorded: #{e.message}")
      end

      sig { params(call: Contracts::ToolCall).returns(Commands::RecordFindings) }
      def findings_command(call)
        Commands::RecordFindings.new(input: Payloads::FindingsInput.new(
          run_id: @input.run_id, turn: @state.turn, tool_call_id: call.id,
          idempotency_key: "#{@input.run_id}:#{@state.turn}:#{call.id}", findings: T.must(@state.findings)
        ))
      end

      sig { params(call: Contracts::ToolCall).returns(Symbol) }
      def finish(call)
        args = call.arguments
        status = args["status"].to_s
        status = Contracts::RunStatus::SUCCEEDED unless MODEL_STATUSES.include?(status)
        listed = args["actions_taken"]
        actions = listed.is_a?(Array) ? listed.map(&:to_s) : nil
        Results.record!(@state, @input, call, Results::FINISHED)
        @state.finish!(status: status, summary: args["summary"].to_s, actions: actions)
        Results::STOP
      end

      # A quiet subagent's progress stays in its transcript (design §12).
      sig { params(text: T.untyped).returns(Symbol) }
      def post_message(text)
        return wait_phase(text, Phase::TOOL_BUILTIN, "post_message needs text") unless @input.quiet

        text.to_s.empty? ? immediate("error: post_message needs text") : immediate(QUIET_NOTE, Results::FINISHED)
      end

      sig { params(name: String).returns(Symbol) }
      def load_skill(name)
        unless @input.plan.skills.any? { |s| s.name == name }
          available = @input.plan.skills.map(&:name).join(", ")
          return immediate("error: unknown skill #{name.inspect}; available: #{available}")
        end

        @state.phase = Phase::TOOL_BUILTIN
        Results::STOP
      end

      sig do
        params(value: T.untyped, phase: String, error: String, blk: T.nilable(T.proc.params(value: String).void))
          .returns(Symbol)
      end
      def wait_phase(value, phase, error, &blk)
        text = value.to_s
        return immediate("error: #{error}") if text.empty?

        blk&.call(text)
        @state.phase = phase
        Results::STOP
      end

      sig { params(content: String, detail: Results::Detail).returns(Symbol) }
      def immediate(content, detail = Results::FAILED)
        Results.immediate(@state, @input, content, detail)
      end
    end
  end
end

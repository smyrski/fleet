# typed: strict
# frozen_string_literal: true

require "json"
require "fleet/contracts"
require "fleet/workflows/boundary"
require "fleet/workflows/builders"
require "fleet/workflows/commands"
require "fleet/workflows/context_tracker"
require "fleet/workflows/dispatcher"
require "fleet/workflows/state"
require "fleet/workflows/trigger_note"

module Fleet
  module Workflows
    # The agent run as an explicit state machine (design §8.2). `next_step` projects the
    # state onto one command; the Temporal workflow executes it and reports back through
    # the consumer methods. Everything nondeterministic (clock, model output, tool results)
    # comes in from outside, so the loop is unit-testable and replay-safe.
    class AgentLoop
      extend T::Sig

      Options = Boundary::Options
      NO_OUTCOME = Contracts::RunOutcome.new(status: "failed", summary: "no outcome recorded")

      sig { returns(State) }
      attr_reader :state

      sig do
        params(input: Contracts::RunInput, state: T.nilable(State), options: Options,
               clock: T.proc.returns(Float)).void
      end
      def initialize(input, state: nil, options: Options.new, clock: -> { Time.now.to_f })
        @input = input
        @options = options
        @state = T.let(state || State.initial(input, clock.call), State)
        @dispatcher = T.let(Dispatcher.new(input, @state, clock, grace: options.subagent_stop_grace_seconds),
                            Dispatcher)
        @boundary = T.let(Boundary.new(input, @state, options, clock), Boundary)
        @builders = T.let(Builders.new(input, @state, @boundary, @dispatcher.builtins), Builders)
        @context = T.let(ContextTracker.new(input, @state), ContextTracker)
      end

      # The subagent half of the loop (design §12); the executor reports child results to it.
      sig { returns(Subagents) }
      def subagents = @dispatcher.subagents

      # A canceled run passes the cancel on to its children first, whatever phase it is in.
      sig { returns(Commands::Any) }
      def next_step = subagents.cancel_command || step

      sig { returns(Commands::Any) }
      def step
        case @state.phase
        when Phase::INIT then @builders.start
        when Phase::TRANSCRIPT then @builders.init_transcript
        when Phase::TURN then turn_command
        when Phase::LLM then @builders.call_llm
        when Phase::AUDIT
          Commands::RecordAudit.new(input: T.must(@state.pending_audit), decision: @state.pending_decision,
                                    approved_call: @dispatcher.approvals.approved_call)
        when Phase::APPEND then @builders.append_transcript
        when Phase::TURN_END
          Commands::EndTurn.new(input: Payloads::TurnEndInput.new(run_id: @input.run_id, turn: @state.turn))
        when Phase::COMPACT then @builders.compact(@options)
        when Phase::FINISH then finish_command
        when Phase::STOP_SANDBOX then @builders.stop_sandbox
        when Phase::DONE then Commands::Done.new(outcome: outcome)
        else tool_command
        end
      end

      # The execution's history size, reported by the executor before each step.
      sig { params(events: Integer, suggested: T::Boolean).void }
      def history_observed(events:, suggested:) = @boundary.observe_history(events: events, suggested: suggested)

      sig { returns(T::Boolean) }
      def done? = @state.phase == Phase::DONE

      sig { returns(T::Boolean) }
      def waiting? = @state.waiting?

      sig { returns(Contracts::RunOutcome) }
      def outcome = @state.outcome || NO_OUTCOME

      # True once a wait that started in `from_phase` should return.
      sig { params(from_phase: String).returns(T::Boolean) }
      def wake?(from_phase)
        return subagents.wake?(from_phase) if [Phase::WAITING_SUBAGENT, Phase::FINISH].include?(from_phase)
        return true if @state.cancel_requested || @state.phase != from_phase

        from_phase == Phase::TURN && !@state.paused
      end

      sig { returns(T::Hash[String, T.untyped]) }
      def status = @state.status(@input.run_id)

      sig { returns(T::Hash[String, T.untyped]) }
      def cost = @boundary.cost

      sig { params(output: Contracts::SandboxStartOutput).void }
      def sandbox_started(output)
        @state.sandbox = output
        @state.phase = Phase::TRANSCRIPT
      end

      sig { params(message: String).void }
      def sandbox_failed(message)
        @state.finish!(status: Contracts::RunStatus::FAILED, summary: "sandbox failed to start: #{message}")
      end

      sig { void }
      def transcript_initialized
        @context.initialized!
        @state.phase = Phase::TURN
      end

      sig { params(output: Contracts::LlmCompleteOutput).void }
      def llm_completed(output)
        @state.turn += 1
        @state.spend_usd_micros += output.cost_usd_micros
        @state.last_text = output.text
        @context.llm_completed!(output)
        if @state.final_turn
          @state.final_turn_done = true
          @state.phase = Phase::TURN
        elsif output.tool_calls.empty?
          @state.finish!(status: Contracts::RunStatus::SUCCEEDED, summary: output.text)
        else
          @state.pending_calls = output.tool_calls.dup
          @dispatcher.advance!
        end
      end

      sig { params(message: String).void }
      def llm_failed(message)
        @state.finish!(status: Contracts::RunStatus::FAILED, summary: "model call failed: #{message}")
      end

      # The provider rejected the request as longer than its context (design §11.3).
      sig { params(message: String).void }
      def llm_context_exceeded(message) = @boundary.context_rejected!(message)

      sig { params(output: Contracts::ToolInvokeOutput).void }
      def tool_completed(output) = @dispatcher.tool_completed(output)

      sig { params(message: String).void }
      def tool_failed(message) = @dispatcher.tool_failed(message)

      sig { params(content: String).void }
      def builtin_completed(content) = @dispatcher.builtin_completed(content)

      sig { params(message: String).void }
      def builtin_failed(message) = @dispatcher.builtin_failed(message)

      sig { void }
      def approval_requested = @dispatcher.approvals.requested

      sig { void }
      def human_asked = @dispatcher.human_asked

      # A compaction's audit event leads to continue-as-new; any other audit is an approval's.
      sig { void }
      def audited = @state.compaction ? @context.audited! : @dispatcher.audited

      # The turn's results are in the transcript. When the sandbox ran a call this turn, the
      # OpenAPPA runtime hears that the turn is over before the next turn starts, so the
      # boundary's continue-as-new and compaction always come after it.
      sig { void }
      def appended
        @context.appended!(@state.results)
        @state.results = []
        @state.phase = @state.turn_end_due ? Phase::TURN_END : Phase::TURN
      end

      # tool.turn_end returned (or failed: it gates nothing, so the run goes on either way).
      sig { void }
      def turn_ended
        @state.turn_end_due = false
        @state.phase = Phase::TURN
      end

      sig { params(output: Payloads::TranscriptCompactOutput).void }
      def compacted(output) = @context.compacted!(output, context_window: @boundary.context_window)

      sig { params(_message: String).void }
      def compact_failed(_message) = @context.failed!

      sig { void }
      def finished
        @state.phase = @state.sandbox ? Phase::STOP_SANDBOX : Phase::DONE
      end

      sig { void }
      def sandbox_stopped = (@state.phase = Phase::DONE)

      # Called by the workflow when a Wait command returns.
      sig { params(timed_out: T::Boolean).void }
      def wait_finished(timed_out:)
        if @state.phase == Phase::TURN
          @state.paused = false if timed_out # the deadline overrides an operator pause
        else
          @dispatcher.wait_finished(timed_out: timed_out, canceled: @state.cancel_requested)
        end
      end

      sig { void }
      def request_cancel = (@state.cancel_requested = true)

      sig { void }
      def pause = (@state.paused = true)

      sig { void }
      def resume = (@state.paused = false)

      sig { params(decision: Contracts::ApprovalDecision).void }
      def approval_decided(decision) = @dispatcher.approvals.decided(decision)

      # approval.record_decision's answer; for an approved call it carries the single-use
      # token control issued for that call alone.
      sig { params(result: T::Hash[String, T.untyped]).void }
      def decided(result) = (@state.approval_token = result["approval_token"])

      sig { params(message: Contracts::HumanMessage).void }
      def human_message(message)
        return @dispatcher.human_replied(message) if @state.phase == Phase::WAITING_HUMAN

        queue_user_message("#{message.from}: #{message.text}")
      end

      # A follow-up from the trigger's source (a resolved alert, a PagerDuty incident event)
      # becomes the next user message (TriggerNote); the run itself decides when to finish.
      sig { params(payload: T::Hash[String, T.untyped]).void }
      def trigger_update(payload) = queue_user_message(TriggerNote.message(payload))

      private

      sig { returns(Commands::Any) }
      def tool_command
        case @state.phase
        when Phase::TOOL_INVOKE then @dispatcher.invoke_command
        when Phase::TOOL_BUILTIN then @dispatcher.builtins.command
        when Phase::APPROVAL_REQUEST then @dispatcher.approval_command
        when Phase::WAITING_APPROVAL
          timeout = [@input.plan.approvals.timeout_seconds.to_f, @boundary.remaining_seconds].min
          Commands::Wait.new(reason: "approval", timeout_seconds: timeout)
        when Phase::ASK_HUMAN then @dispatcher.builtins.wait_human_command
        when Phase::WAITING_HUMAN then Commands::Wait.new(reason: "human", timeout_seconds: @boundary.remaining_seconds)
        else subagents.command
        end
      end

      sig { returns(Commands::Any) }
      def finish_command = subagents.drain_command || @builders.finish(outcome)

      sig { params(text: String).void }
      def queue_user_message(text)
        @state.queued_messages << Payloads::TranscriptEntry.new(id: "#{@input.run_id}:msg:#{@state.next_id}",
                                                                role: "user", content: text)
      end

      sig { returns(Commands::Any) }
      def turn_command
        if @state.paused && !@state.cancel_requested
          return Commands::Wait.new(reason: "paused", timeout_seconds: @boundary.remaining_seconds)
        end

        if @state.queued_messages.any?
          @state.results = @state.queued_messages
          @state.queued_messages = []
          @state.phase = Phase::APPEND
          return next_step
        end
        @boundary.evaluate!
        return next_step if @state.phase != Phase::TURN
        if @state.continue_requested || @boundary.continue_due?
          return Commands::ContinueAsNew.new(state: @boundary.carried_state)
        end

        @state.phase = @boundary.context_phase
        next_step
      end
    end
  end
end

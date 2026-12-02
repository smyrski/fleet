# typed: strict
# frozen_string_literal: true

require "json"
require "fleet/contracts"
require "fleet/workflows/approvals"
require "fleet/workflows/builtins"
require "fleet/workflows/commands"
require "fleet/workflows/loop_detector"
require "fleet/workflows/policy"
require "fleet/workflows/results"
require "fleet/workflows/state"
require "fleet/workflows/subagents"
require "fleet/workflows/taint_gate"

module Fleet
  module Workflows
    # The tool-call half of the agent loop: classifies each pending call (loop detection,
    # tool-call budget, builtin or policy check), produces the command for it and consumes
    # its result. Operates on the shared State; the AgentLoop owns turn boundaries.
    class Dispatcher
      extend T::Sig

      UNKNOWN_OUTCOME_NOTE = "The call was interrupted and may or may not have taken effect. Do not retry it; " \
                             "verify its effect with a read-only tool instead."

      sig { returns(Builtins) }
      attr_reader :builtins

      sig { returns(Approvals) }
      attr_reader :approvals

      sig { returns(Subagents) }
      attr_reader :subagents

      sig { params(input: Contracts::RunInput, state: State, clock: T.proc.returns(Float), grace: Float).void }
      def initialize(input, state, clock, grace: Subagents::DEFAULT_GRACE_SECONDS)
        @input = input
        @state = state
        @subagents = T.let(Subagents.new(input, state, clock, -> { advance! }, grace: grace), Subagents)
        @builtins = T.let(Builtins.new(input, state, @subagents), Builtins)
        @approvals = T.let(Approvals.new(input, state, clock), Approvals)
        @taint = T.let(TaintGate.new(input, state), TaintGate)
      end

      # Process pending calls until one needs an activity or a wait, or none are left.
      sig { void }
      def advance!
        loop do
          call = @state.pending_calls.first
          if call.nil?
            @state.phase = Phase::APPEND
            return
          end
          return if classify!(call) == Results::STOP
        end
      end

      # ---- commands for the current call ---------------------------------------------

      sig { returns(Commands::InvokeTool) }
      def invoke_command
        call = Results.current_call(@state)
        tool = T.must(find_tool(call.name))
        Commands::InvokeTool.new(input: Contracts::ToolInvokeInput.new(
          run_id: @input.run_id, turn: @state.turn, call: Results.invocation(call, tool, @state.findings), tool: tool,
          idempotency_key: "#{@input.run_id}:#{@state.turn}:#{call.id}",
          approved: @state.approved, approval_id: @state.approval_id, approval_token: @state.approval_token
        ))
      end

      sig { returns(Commands::RequestApproval) }
      def approval_command
        @approvals.command(T.must(find_tool(Results.current_call(@state).name)))
      end

      # ---- results ---------------------------------------------------------------------

      # An `execute_remedy_plan` whose OpenAPPA authority consult is pending comes back
      # AWAITING_APPROVAL: the workflow waits for that approval like one it raised itself, and
      # on approval executes the remedy again (design §9.6). One that is still pending after
      # an approval is an ordinary result, so a call never waits twice.
      sig { params(output: Contracts::ToolInvokeOutput).void }
      def tool_completed(output)
        @state.turn_end_due = true
        call = Results.current_call(@state)
        tool = T.must(find_tool(call.name))
        approval_id = output.approval_id
        if output.status == Contracts::ToolStatus::AWAITING_APPROVAL && approval_id && !@state.approved
          @approvals.await!(call, approval_id)
          return record!(call, Results::Status::AWAITING_APPROVAL, @approvals.authority_decision)
        end

        if output.status == Contracts::ToolStatus::OK && tool.risk != Contracts::Risk::READ
          @state.actions_taken << "#{call.name}(#{JSON.generate(call.arguments)})"
        end
        complete!(result_content(output), Results.invoked(output, policy(call, tool), @state.approval_id),
                  content_ref: output.content_ref)
        @state.approval_spent!
        advance!
      end

      sig { params(message: String).void }
      def tool_failed(message)
        @state.turn_end_due = true
        call = Results.current_call(@state)
        decision = policy(call, T.must(find_tool(call.name)))
        complete!("error: tool activity failed: #{message}",
                  Results::Detail.new(status: Results::Status::FAILED, result_status: Results::ERROR,
                                      decision: decision, approval_id: @state.approval_id))
        @state.approval_spent!
        advance!
      end

      sig { params(content: String).void }
      def builtin_completed(content)
        complete!(content, Results::FINISHED)
        advance!
      end

      sig { params(message: String).void }
      def builtin_failed(message)
        complete!("error: #{message}", Results::FAILED)
        advance!
      end

      sig { void }
      def audited
        @approvals.audited
        return advance! unless @state.approved

        call = Results.current_call(@state)
        record!(call, Results::Status::STARTED, policy(call, T.must(find_tool(call.name))))
      end

      sig { void }
      def human_asked = (@state.phase = Phase::WAITING_HUMAN)

      sig { params(message: Contracts::HumanMessage).void }
      def human_replied(message)
        @state.question = nil
        complete!("#{message.from}: #{message.text}", Results::FINISHED)
        advance!
      end

      # A wait (approval or human) returned: answered elsewhere, timed out, or canceled.
      sig { params(timed_out: T::Boolean, canceled: T::Boolean).void }
      def wait_finished(timed_out:, canceled:)
        case @state.phase
        when Phase::WAITING_APPROVAL
          if timed_out
            @approvals.timed_out
          elsif canceled
            abort_wait("run cancel requested while waiting for approval")
          end
        when Phase::WAITING_HUMAN
          if timed_out
            abort_wait("no human reply before the wallclock deadline")
          elsif canceled
            abort_wait("run cancel requested while waiting for a human reply")
          end
        end
      end

      # A wait (approval or human) ended without an answer: cancel or deadline.
      sig { params(reason: String).void }
      def abort_wait(reason)
        approval_id = @state.pending_approval&.id
        @state.pending_approval = nil
        @state.question = nil
        complete!("error: #{reason}", Results::Detail.new(status: Results::Status::FAILED,
                                                          result_status: Results::ERROR, approval_id: approval_id))
        advance!
      end

      private

      sig { params(name: String).returns(T.nilable(Contracts::ToolSchema)) }
      def find_tool(name)
        @input.plan.tools.find { |t| t.name == name }
      end

      sig { params(output: Contracts::ToolInvokeOutput).returns(String) }
      def result_content(output)
        case output.status
        when Contracts::ToolStatus::UNKNOWN_OUTCOME then "UNKNOWN_OUTCOME: #{output.content}\n#{UNKNOWN_OUTCOME_NOTE}"
        when Contracts::ToolStatus::OK then output.content
        else "#{output.status}: #{output.content}"
        end
      end

      sig { params(call: Contracts::ToolCall).returns(Symbol) }
      def classify!(call)
        diagnostic = record_fingerprint(call)
        if diagnostic
          Results.record!(@state, @input, call, Results::FAILED, content: diagnostic)
          @state.finish!(status: Contracts::RunStatus::FAILED, summary: diagnostic)
          return Results::STOP
        end
        max = @input.plan.budget.max_tool_calls
        if @state.tool_calls >= max
          return immediate("error: tool call budget exhausted (max_tool_calls=#{max}); no further tools may be called")
        end

        @state.tool_calls += 1
        tool = find_tool(call.name)
        return @builtins.classify(call) if tool&.source == "builtin" || (tool.nil? && call.name == "finish")
        return immediate("error: unknown tool #{call.name.inspect}") if tool.nil?

        external!(call, tool)
      end

      sig { params(call: Contracts::ToolCall).returns(T.nilable(String)) }
      def record_fingerprint(call)
        @state.recent_calls << LoopDetector.fingerprint(call)
        @state.recent_calls.shift while @state.recent_calls.size > LoopDetector::WINDOW
        LoopDetector.detect(@state.recent_calls)
      end

      sig { params(call: Contracts::ToolCall, tool: Contracts::ToolSchema).returns(Symbol) }
      def external!(call, tool)
        decision = policy(call, tool)
        case decision.action
        when Policy::DENY
          Results.immediate(@state, @input, "denied: #{decision.reason}",
                            Results::Detail.new(status: Results::Status::DENIED, decision: decision))
        when Policy::REQUIRE_APPROVAL
          @approvals.request!(call, tool, decision.reason)
          record!(call, Results::Status::AWAITING_APPROVAL, decision)
          Results::STOP
        else
          @state.approved = false
          @state.phase = Phase::TOOL_INVOKE
          record!(call, Results::Status::STARTED, decision)
          Results::STOP
        end
      end

      sig { params(call: Contracts::ToolCall, tool: Contracts::ToolSchema).returns(Contracts::PolicyDecision) }
      def policy(call, tool) = @taint.decide(call, tool)

      # A non-final record (started, awaiting approval) of the current call.
      sig { params(call: Contracts::ToolCall, status: String, decision: Contracts::PolicyDecision).void }
      def record!(call, status, decision)
        Results.record!(@state, @input, call,
                        Results::Detail.new(status: status, decision: decision,
                                            approval_id: @state.pending_approval&.id || @state.approval_id))
      end

      sig { params(content: String).returns(Symbol) }
      def immediate(content)
        Results.immediate(@state, @input, content)
      end

      # A finished call may have read untrusted data (TaintGate#finished).
      sig { params(content: String, detail: Results::Detail, content_ref: T.nilable(String)).void }
      def complete!(content, detail, content_ref: nil)
        call = Results.current_call(@state)
        Results.complete!(@state, @input, content, detail, content_ref: content_ref)
        @taint.finished(call) if detail.status == Results::Status::FINISHED
      end
    end
  end
end

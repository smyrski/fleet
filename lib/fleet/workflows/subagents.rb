# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/workflows/commands"
require "fleet/workflows/results"
require "fleet/workflows/state"
require "fleet/workflows/subagent_limits"
require "fleet/workflows/subagent_payloads"
require "fleet/workflows/subagent_replies"
require "fleet/workflows/subagent_stops"
require "fleet/workflows/subagent_taint"

module Fleet
  module Workflows
    # The parent's side of subagents (design §12), pure over State like the rest of the loop.
    #
    # `spawn_subagent` passes SubagentLimits and then, like `await_subagents`, the parent's
    # OpenAPPA runtime (SUBAGENT_CHECK, tool.builtin_call), whose allowance is the spawn
    # binding the child carries. The child is prepared and started as a child workflow
    # (SUBAGENT_SPAWN); waiting for children collects each one's actual spend from the
    # registry as it ends (WAITING_SUBAGENT, SubagentStops); their answers reach the model
    # only through the call's OpenAPPA tool_result (SUBAGENT_RESULT, tool.builtin_result).
    class Subagents
      extend T::Sig

      Handle = Payloads::SubagentHandle
      Status = Payloads::ToolCallStatus
      DEFAULT_GRACE_SECONDS = 120.0 # a stopping child's time before the next escalation
      SPAWN = "spawn_subagent"
      AWAIT = "await_subagents"

      sig do
        params(input: Contracts::RunInput, state: State, clock: T.proc.returns(Float), advance: T.proc.void,
               grace: Float).void
      end
      def initialize(input, state, clock, advance, grace: DEFAULT_GRACE_SECONDS)
        @input = input
        @state = state
        @advance = advance
        @limits = T.let(SubagentLimits.new(input, state, clock), SubagentLimits)
        @stops = T.let(SubagentStops.new(state, clock, grace, -> { @limits.remaining_seconds }), SubagentStops)
      end

      sig { returns(Float) }
      def grace = @stops.grace

      sig { returns(T.nilable(Commands::CancelSubagents)) }
      def cancel_command = @stops.cancel_command

      sig { returns(T.nilable(Commands::Any)) }
      def drain_command = @stops.drain_command

      # True once a subagent wait that started in `from_phase` (WAITING_SUBAGENT, FINISH)
      # should return.
      sig { params(from_phase: String).returns(T::Boolean) }
      def wake?(from_phase) = @stops.wake?(from_phase == Phase::FINISH ? @state.live_subagents : awaited)

      # ---- classification (Builtins#classify) ------------------------------------------

      sig { params(call: Contracts::ToolCall).returns(Symbol) }
      def spawn!(call)
        args = call.arguments
        error = @limits.refusal(args)
        return immediate("error: #{error}") if error

        budget = @limits.carve(args["budget_usd"])
        return immediate("error: #{budget}") if budget.is_a?(String)

        @state.subagent_seq += 1
        @state.spawn = Payloads::SpawnRequest.new(
          call_id: call.id, agent: @limits.agent_ref(args["agent"].to_s), task: args["task"].to_s,
          context: args["context"] || {}, max_usd_micros: budget, wait: args["wait"] != false,
          max_wallclock_seconds: @limits.remaining_seconds.floor,
          child_run_id: "#{@input.run_id}_s#{@state.subagent_seq}"
        )
        check!(call)
      end

      sig { params(call: Contracts::ToolCall).returns(Symbol) }
      def await!(call)
        listed = call.arguments["run_ids"]
        return immediate("error: run_ids must be a list of subagent run ids") unless listed.nil? || listed.is_a?(Array)

        known = @state.subagents.map(&:run_id)
        targets = listed.nil? ? known : listed.map(&:to_s).uniq
        unknown = targets - known
        return immediate("error: no subagent to await with run id #{unknown.join(', ')}") if unknown.any?
        return immediate("error: no subagents to await") if targets.empty?

        @state.spawn = nil
        @state.awaiting = targets
        check!(call)
      end

      # ---- commands ----------------------------------------------------------------------

      sig { returns(Commands::Any) }
      def command
        case @state.phase
        when Phase::SUBAGENT_CHECK then Commands::CheckBuiltin.new(input: invoke_input)
        when Phase::SUBAGENT_SPAWN then spawn_command
        when Phase::WAITING_SUBAGENT then await_command
        else report_command # SUBAGENT_RESULT
        end
      end

      # ---- results -----------------------------------------------------------------------

      # The parent's OpenAPPA runtime answered the call: a denial is the call's result; an
      # allowed spawn is bound to this call, an allowed await starts waiting.
      sig { params(output: Contracts::ToolInvokeOutput).void }
      def checked(output)
        @state.turn_end_due = true
        unless output.status == Contracts::ToolStatus::OK
          return reply!("#{output.status}: #{output.content}",
                        Results::Detail.new(status: Status::DENIED, decision: output.decision))
        end

        call = Results.current_call(@state)
        record!(call, Status::STARTED, @state.subagent_check = output.decision)
        spawn = @state.spawn
        if spawn
          spawn.spawn_binding = idempotency_key(call)
          @state.phase = Phase::SUBAGENT_SPAWN
        else
          @state.phase = Phase::WAITING_SUBAGENT
        end
      end

      sig { params(message: String).void }
      def check_failed(message)
        @state.turn_end_due = true
        reply!("error: the OpenAPPA check failed: #{message}", Results::FAILED)
      end

      sig { params(output: Payloads::SubagentPrepareOutput).void }
      def started(output)
        spawn = T.must(@state.spawn)
        handle = Handle.new(run_id: output.run_input.run_id, workflow_id: output.workflow_id,
                            agent: output.run_input.plan.agent.to_s, call_id: spawn.call_id,
                            reserved_usd_micros: output.run_input.plan.budget.max_usd_micros)
        @state.subagents << handle
        @state.subagents_spawned += 1
        if spawn.wait
          @state.awaiting = [handle.run_id]
          @state.phase = Phase::WAITING_SUBAGENT
        else
          @state.subagent_reply = SubagentReplies.started(handle)
          @state.phase = Phase::SUBAGENT_RESULT
        end
      end

      sig { params(message: String).void }
      def spawn_failed(message) = reply!("error: the subagent did not start: #{message}", Results::FAILED)

      # The child's workflow ended (its result or failure arrived on the parent's side).
      sig { params(run_id: String, error: T.nilable(String)).void }
      def finished(run_id, error: nil)
        handle = find(run_id)
        return if handle.nil? || handle.status != Handle::RUNNING

        handle.status = Handle::FINISHED
        handle.error = error
      end

      sig { params(run_id: String, output: Payloads::SubagentCollectOutput).void }
      def collected(run_id, output)
        handle = T.must(find(run_id))
        handle.status = Handle::COLLECTED
        handle.outcome = output
        @state.subagent_spend_usd_micros += output.spend_usd_micros
      end

      # The registry could not be read: the child is settled at its reservation, the most
      # it was allowed to spend.
      sig { params(run_id: String, message: String).void }
      def collect_failed(run_id, message)
        reserved = T.must(find(run_id)).reserved_usd_micros
        summary = "the subagent's record could not be read: #{message}"
        collected(run_id, Payloads::SubagentCollectOutput.new(status: "unknown", summary:, spend_usd_micros: reserved))
      end

      # OpenAPPA answered the call's result: what it let through is what the model reads.
      sig { params(output: Contracts::ToolInvokeOutput).void }
      def reported(output)
        returned!
        ok = output.status == Contracts::ToolStatus::OK
        detail = Results::Detail.new(status: ok ? Status::FINISHED : Status::DENIED,
                                     result_status: ok ? Results::OK : nil,
                                     decision: output.decision || @state.subagent_check) # the call's allowance
        reply!(ok ? output.content : "#{output.status}: #{output.content}", detail)
      end

      sig { params(message: String).void }
      def report_failed(message)
        returned!
        reply!("error: the OpenAPPA check of the answer failed: #{message}", Results::FAILED)
      end

      private

      sig { returns(Commands::SpawnSubagent) }
      def spawn_command
        Commands::SpawnSubagent.new(input: T.must(@state.spawn).prepare_input(@input, @state.trust, @state.tainted_by))
      end

      # The awaited children are waited for and collected; once all are, their answers go
      # to OpenAPPA.
      sig { returns(Commands::Any) }
      def await_command
        targets = awaited
        @stops.settle(targets, stopping: @stops.stopping?) || begin
          @state.subagent_reply = SubagentReplies.answers(targets)
          @state.phase = Phase::SUBAGENT_RESULT
          report_command
        end
      end

      sig { returns(Commands::ReportBuiltin) }
      def report_command
        Commands::ReportBuiltin.new(input: Payloads::BuiltinResultInput.new(invoke: invoke_input,
                                                                            content: @state.subagent_reply.to_s))
      end

      sig { params(call: Contracts::ToolCall).returns(Symbol) }
      def check!(call)
        @state.subagent_reply = nil
        @state.phase = Phase::SUBAGENT_CHECK
        record!(call, Status::STARTED)
        Results::STOP
      end

      sig { returns(T::Array[Handle]) }
      def awaited = @state.subagents.select { |h| @state.awaiting.include?(h.run_id) }

      sig { params(run_id: String).returns(T.nilable(Handle)) }
      def find(run_id) = @state.subagents.find { |h| h.run_id == run_id }

      # The awaited children's answers have reached the model (or were withheld): they
      # leave the state.
      sig { void }
      def returned!
        @state.turn_end_due = true
        done = @state.subagents.select { |h| @state.awaiting.include?(h.run_id) && h.status == Handle::COLLECTED }
        SubagentTaint.absorb(@input.plan.taint, @state, done)
        @state.subagents -= done
      end

      sig { params(content: String, detail: Results::Detail).void }
      def reply!(content, detail)
        Results.complete!(@state, @input, content, detail)
        @state.spawn = nil
        @state.awaiting = []
        @state.subagent_reply = nil
        @advance.call
      end

      sig { params(call: Contracts::ToolCall, status: String, decision: T.nilable(Contracts::PolicyDecision)).void }
      def record!(call, status, decision = nil)
        Results.record!(@state, @input, call, Results::Detail.new(status: status, decision: decision))
      end

      sig { returns(Contracts::ToolInvokeInput) }
      def invoke_input
        call = Results.current_call(@state)
        Contracts::ToolInvokeInput.new(run_id: @input.run_id, turn: @state.turn, call: call,
                                       tool: T.must(@input.plan.tools.find { |t| t.name == call.name }),
                                       idempotency_key: idempotency_key(call))
      end

      sig { params(call: Contracts::ToolCall).returns(String) }
      def idempotency_key(call) = "#{@input.run_id}:#{@state.turn}:#{call.id}"

      sig { params(content: String).returns(Symbol) }
      def immediate(content) = Results.immediate(@state, @input, content)
    end
  end
end

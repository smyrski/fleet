# typed: strict
# frozen_string_literal: true

require "temporalio/workflow"
require "temporalio/cancellation"
require "fleet/contracts"
require "fleet/telemetry/workflow_trace"
require "fleet/workflows/activity_catalog"
require "fleet/workflows/agent_loop"
require "fleet/workflows/subagent_runner"

module Fleet
  module Workflows
    # Raised inside a Wait when its timer fires.
    class WaitTimeout < StandardError; end

    # Executes AgentLoop commands inside a running workflow: one activity per command, by
    # name, on the task queue the catalog assigns, with results fed back to the loop.
    # Lives apart from the workflow definition so the definition holds only the Temporal DSL.
    class Executor
      extend T::Sig

      Catalog = ActivityCatalog
      Cmd = Commands
      Payload = T.type_alias { T::Hash[String, T.untyped] }

      # The run status the registry shows while a wait of each reason lasts (design §8.6);
      # a paused run keeps its status.
      WAIT_STATUSES = T.let({ "approval" => Contracts::RunStatus::WAITING_APPROVAL,
                              "human" => Contracts::RunStatus::WAITING_HUMAN }.freeze, T::Hash[String, String])

      sig { returns(T::Boolean) }
      attr_reader :continuing

      sig do
        params(loop: AgentLoop, run_id: String, run_input_hash: Payload, options: AgentLoop::Options).void
      end
      def initialize(loop:, run_id:, run_input_hash:, options:)
        @loop = loop
        @run_id = run_id
        @run_input_hash = run_input_hash
        @options = options
        @continuing = T.let(false, T::Boolean)
        @trace = T.let(Telemetry::WorkflowTrace.new(run_id), Telemetry::WorkflowTrace)
        run_activity = ->(name, payload) { activity(name, payload) }
        @subagents = T.let(SubagentRunner.new(subagents: loop.subagents, activity: run_activity), SubagentRunner)
      end

      # The ensure path's subagent half: children still running are cancelled and waited for.
      sig { void }
      def stop_subagents = @subagents.stop_all

      # Drives the loop to completion; raises ContinueAsNewError when the loop asks for it.
      sig { returns(Payload) }
      def run
        until @loop.done?
          @loop.history_observed(events: Temporalio::Workflow.current_history_length,
                                 suggested: Temporalio::Workflow.continue_as_new_suggested)
          step = @loop.next_step
          record_tool_calls
          @trace.step(model_call: step.is_a?(Cmd::CallLlm), turn: @loop.state.turn + 1)
          dispatch(step)
        end
        @loop.outcome.to_h
      ensure
        @trace.close
      end

      # Runs an activity with a cancellation detached from the workflow's (for ensure paths).
      sig { params(name: String, payload: Payload).void }
      def detached_activity(name, payload) = activity(name, payload, cancellation: Temporalio::Cancellation.new)

      private

      sig { params(cmd: Commands::Any).void }
      def dispatch(cmd)
        case cmd
        when Cmd::StartSandbox then start_sandbox(cmd)
        when Cmd::InitTranscript then simple(Catalog::TRANSCRIPT_INIT, cmd.input.to_h) { @loop.transcript_initialized }
        when Cmd::CallLlm then call_llm(cmd)
        when Cmd::AppendTranscript then simple(Catalog::TRANSCRIPT_APPEND, cmd.input.to_h) { @loop.appended }
        when Cmd::Compact then compact(cmd)
        when Cmd::RecordAudit then record_audit(cmd)
        when Cmd::Finish then finish(cmd)
        when Cmd::StopSandbox then simple(Catalog::SANDBOX_STOP, cmd.input.to_h) { @loop.sandbox_stopped }
        when Cmd::ContinueAsNew then continue_as_new(cmd)
        when Cmd::Wait then wait(cmd)
        else dispatch_tool(cmd)
        end
      end

      sig { params(cmd: Commands::Any).void }
      def dispatch_tool(cmd)
        case cmd
        when Cmd::InvokeTool then invoke_tool(cmd)
        when Cmd::EndTurn then end_turn(cmd)
        when Cmd::RequestApproval then simple(Catalog::APPROVAL_REQUEST, cmd.input.to_h) { @loop.approval_requested }
        when Cmd::WaitHuman then simple(Catalog::NOTIFY_MESSAGE, cmd.notify.to_h) { @loop.human_asked }
        when Cmd::Notify then builtin(Catalog::NOTIFY_MESSAGE, cmd.input.to_h) { "posted" }
        when Cmd::LoadSkill then builtin(Catalog::TRANSCRIPT_LOAD_SKILL, cmd.input.to_h) { |out| out["content"] }
        when Cmd::ReadMore then builtin(Catalog::TOOL_READ_MORE, cmd.input.to_h) { |out| out["content"] }
        when Cmd::Memory then memory(cmd)
        when Cmd::RecordFindings then builtin(Catalog::FINDINGS_RECORD, cmd.input.to_h) { |out| out["content"] }
        else @subagents.run(cmd) # Done never reaches dispatch
        end
      end

      # Runs an activity that cannot fail the run (it retries until it succeeds) and advances.
      sig { params(name: String, payload: Payload, blk: T.proc.void).void }
      def simple(name, payload, &blk)
        activity(name, payload)
        blk.call
      end

      # An approval decision lands on its request record (the registry's source of truth for
      # who decided) before the audit event; both activities are idempotent. A granted one
      # comes back with the call's single-use approval token.
      sig { params(cmd: Commands::RecordAudit).void }
      def record_audit(cmd)
        cmd.decision_payload&.then { |payload| @loop.decided(activity(Catalog::APPROVAL_RECORD_DECISION, payload)) }
        simple(Catalog::REGISTRY_RECORD_AUDIT, cmd.input.to_h) { @loop.audited }
      end

      # Writes the tool-call records the loop buffered since the last command. Records are
      # keyed by idempotency key, so a retried activity rewrites the same rows.
      sig { void }
      def record_tool_calls
        state = @loop.state
        return if state.call_records.empty?

        activity(Catalog::REGISTRY_RECORD_TOOL_CALLS,
                 Payloads::RecordToolCallsInput.new(run_id: @run_id, calls: state.call_records).to_h)
        state.call_records = []
      end

      sig { params(status: String).void }
      def update_status(status)
        activity(Catalog::REGISTRY_UPDATE_RUN, Payloads::UpdateRunInput.new(run_id: @run_id,
                                                                            changes: { "status" => status }).to_h)
      end

      # The run is `running` once its sandbox is up: before that, `pending` means admitted
      # but not yet working. Written outside the guard so a failed status write is not
      # mistaken for a failed sandbox start.
      sig { params(cmd: Commands::StartSandbox).void }
      def start_sandbox(cmd)
        guarded(Catalog::SANDBOX_START, cmd.input.to_h, @loop.method(:sandbox_failed)) do |out|
          @loop.sandbox_started(Contracts::SandboxStartOutput.from_hash(out))
        end
        update_status(Contracts::RunStatus::RUNNING) if @loop.state.sandbox
      end

      # A context-length rejection goes back to the loop to compact and retry (design §11.3).
      sig { params(cmd: Commands::CallLlm).void }
      def call_llm(cmd)
        out = activity(Catalog::LLM_COMPLETE, cmd.input.to_h)
        @loop.llm_completed(Contracts::LlmCompleteOutput.from_hash(out))
      rescue Temporalio::Error::ActivityError => e
        cause = e.cause
        too_long = cause.is_a?(Temporalio::Error::ApplicationError) && cause.type == Catalog::CONTEXT_LENGTH_ERROR
        too_long ? @loop.llm_context_exceeded(failure_message(e)) : @loop.llm_failed(failure_message(e))
      end

      # A failed compaction is reported to the loop, which carries on uncompacted.
      sig { params(cmd: Commands::Compact).void }
      def compact(cmd)
        guarded(Catalog::TRANSCRIPT_COMPACT, cmd.input.to_h, @loop.method(:compact_failed)) do |out|
          @loop.compacted(Payloads::TranscriptCompactOutput.from_hash(out))
        end
      end

      sig { params(cmd: Commands::InvokeTool).void }
      def invoke_tool(cmd)
        spec = Catalog.tool_spec(run_id: cmd.input.run_id, tool: cmd.input.tool)
        guarded(spec.name, cmd.input.to_h, @loop.method(:tool_failed), spec: spec) do |out|
          @loop.tool_completed(Contracts::ToolInvokeOutput.from_hash(out))
        end
      end

      # A turn end gates nothing (the runtime always acks it), so a failure is logged and the
      # run goes on: a call the runtime still holds open is closed by the next one.
      sig { params(cmd: Commands::EndTurn).void }
      def end_turn(cmd)
        begin
          activity(Catalog::TOOL_TURN_END, cmd.input.to_h)
        rescue Temporalio::Error::ActivityError => e
          Temporalio::Workflow.logger.warn("OpenAPPA turn_end failed: #{failure_message(e)}")
        end
        @loop.turn_ended
      end

      sig { params(name: String, payload: Payload, blk: T.proc.params(out: Payload).returns(T.untyped)).void }
      def builtin(name, payload, &blk)
        guarded(name, payload, @loop.method(:builtin_failed)) { |out| @loop.builtin_completed(blk.call(out).to_s) }
      end

      # Runs an activity whose failure (after retries) is reported to the loop instead of
      # failing the run.
      sig do
        params(name: String, payload: Payload, on_error: Method, spec: T.nilable(ActivityCatalog::Spec),
               blk: T.proc.params(out: Payload).void).void
      end
      def guarded(name, payload, on_error, spec: nil, &blk)
        blk.call(activity(name, payload, spec: spec))
      rescue Temporalio::Error::ActivityError => e
        on_error.call(failure_message(e))
      end

      sig { params(cmd: Commands::Memory).void }
      def memory(cmd)
        name = cmd.input.op == "set" ? Catalog::MEMORY_SET : Catalog::MEMORY_GET
        builtin(name, cmd.input.to_h) do |out|
          out["found"] == false ? "(no value stored for #{cmd.input.key.inspect})" : out["content"]
        end
      end

      sig { params(cmd: Commands::Finish).void }
      def finish(cmd)
        activity(Catalog::REGISTRY_UPDATE_RUN, cmd.update.to_h)
        notify = cmd.notify
        if notify
          begin
            activity(Catalog::NOTIFY_MESSAGE, notify.to_h)
          rescue Temporalio::Error::ActivityError => e
            Temporalio::Workflow.logger.warn("final notification failed: #{failure_message(e)}")
          end
        end
        @loop.finished
      end

      sig { params(cmd: Commands::ContinueAsNew).void }
      def continue_as_new(cmd)
        Temporalio::Workflow.wait_condition { Temporalio::Workflow.all_handlers_finished? }
        @continuing = true
        raise Temporalio::Workflow::ContinueAsNewError.new(
          @run_input_hash, { "state" => cmd.state.to_h, "options" => @options.to_h }
        )
      end

      sig { params(cmd: Commands::Wait).void }
      def wait(cmd)
        from = @loop.state.phase # before the status write: a signal may land while it runs
        status = WAIT_STATUSES[cmd.reason]
        update_status(status) if status
        timed_out = @trace.waiting(cmd.reason) do
          Temporalio::Workflow.timeout(cmd.timeout_seconds, WaitTimeout, "wait #{cmd.reason}") do
            Temporalio::Workflow.wait_condition { @loop.wake?(from) }
          end
          false
        rescue WaitTimeout
          true
        end
        update_status(Contracts::RunStatus::RUNNING) if status
        @loop.wait_finished(timed_out: timed_out)
      end

      sig do
        params(name: String, payload: Payload, cancellation: Temporalio::Cancellation,
               spec: T.nilable(ActivityCatalog::Spec)).returns(Payload)
      end
      def activity(name, payload, cancellation: Temporalio::Workflow.cancellation, spec: nil)
        spec ||= Catalog.spec(name, run_id: @run_id)
        T.cast(Temporalio::Workflow.execute_activity(name, payload, cancellation: cancellation, **spec.to_options),
               Payload)
      end

      sig { params(error: Temporalio::Error::ActivityError).returns(String) }
      def failure_message(error) = (error.cause || error).message
    end
  end
end

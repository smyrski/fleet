# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/workflows/payloads"
require "fleet/workflows/state"

module Fleet
  module Workflows
    # Commands returned by AgentLoop#next_step. The Temporal workflow executes each one and
    # feeds the result back; the loop itself never performs side effects.
    module Commands
      class StartSandbox < T::Struct
        const :input, Contracts::SandboxStartInput
      end

      class InitTranscript < T::Struct
        const :input, Payloads::TranscriptInitInput
      end

      class CallLlm < T::Struct
        const :input, Contracts::LlmCompleteInput
      end

      class InvokeTool < T::Struct
        const :input, Contracts::ToolInvokeInput
      end

      class RequestApproval < T::Struct
        const :input, Payloads::ApprovalRequestInput
      end

      class WaitHuman < T::Struct
        const :question, String
        const :call_id, String
        const :notify, Payloads::NotifyMessageInput
      end

      class Notify < T::Struct
        const :input, Payloads::NotifyMessageInput
      end

      class LoadSkill < T::Struct
        const :input, Payloads::LoadSkillInput
      end

      class ReadMore < T::Struct
        const :input, Payloads::ReadMoreInput
      end

      class Memory < T::Struct
        const :input, Payloads::MemoryInput
      end

      # Store a report_findings version (findings.record).
      class RecordFindings < T::Struct
        const :input, Payloads::FindingsInput
      end

      # Tell the OpenAPPA runtime the turn is over (tool.turn_end on the sandbox).
      class EndTurn < T::Struct
        const :input, Payloads::TurnEndInput
      end

      # Subagents (design §12). The OpenAPPA tool_call of a builtin the workflow runs itself
      # (tool.builtin_call on the sandbox).
      class CheckBuiltin < T::Struct
        const :input, Contracts::ToolInvokeInput
      end

      # Prepare the child (subagent.prepare), then start it as a child workflow.
      class SpawnSubagent < T::Struct
        const :input, Payloads::SubagentPrepareInput
      end

      # Settle a child that ended (subagent.collect).
      class CollectSubagent < T::Struct
        const :input, Payloads::SubagentCollectInput
      end

      # Stop children: the `cancel` signal (one summarizing turn), or with `hard` Temporal
      # cancellation.
      class CancelSubagents < T::Struct
        const :run_ids, T::Array[String]
        const :hard, T::Boolean, default: false
      end

      # The OpenAPPA tool_result of a workflow-run builtin (tool.builtin_result).
      class ReportBuiltin < T::Struct
        const :input, Payloads::BuiltinResultInput
      end

      class AppendTranscript < T::Struct
        const :input, Payloads::TranscriptAppendInput
      end

      class Compact < T::Struct
        const :input, Payloads::TranscriptCompactInput
      end

      class RecordAudit < T::Struct
        const :input, Payloads::RecordAuditInput
        # An approval decision to persist on its request record first (approval.record_decision).
        const :decision, T.nilable(Contracts::ApprovalDecision), default: nil
        # For a granted approval: the call as it will run, its tool, the tool's pinned argument
        # names and the approval's timeout, for the call's single-use approval token.
        const :approved_call, T.nilable(T::Hash[String, T.untyped]), default: nil

        extend T::Sig

        # What approval.record_decision is sent: the decision and, for a granted call, the call.
        sig { returns(T.nilable(T::Hash[String, T.untyped])) }
        def decision_payload = decision&.to_h&.merge({ "approved_call" => approved_call }.compact)
      end

      class Finish < T::Struct
        const :outcome, Contracts::RunOutcome
        const :update, Payloads::UpdateRunInput
        const :notify, T.nilable(Payloads::NotifyMessageInput), default: nil
      end

      class StopSandbox < T::Struct
        const :input, Contracts::SandboxStopInput
      end

      class ContinueAsNew < T::Struct
        const :state, State
      end

      # Block until a signal changes the loop's phase or the timeout elapses (never longer
      # than the remaining wallclock budget).
      class Wait < T::Struct
        const :reason, String # paused | approval | human
        const :timeout_seconds, Float
      end

      class Done < T::Struct
        const :outcome, Contracts::RunOutcome
      end

      Any = T.type_alias do
        T.any(StartSandbox, InitTranscript, CallLlm, InvokeTool, RequestApproval, WaitHuman, Notify, LoadSkill,
              ReadMore, Memory, RecordFindings, AppendTranscript, EndTurn, Compact, RecordAudit, Finish, StopSandbox,
              ContinueAsNew, Wait, Done, CheckBuiltin, SpawnSubagent, CollectSubagent, CancelSubagents, ReportBuiltin)
      end
    end
  end
end

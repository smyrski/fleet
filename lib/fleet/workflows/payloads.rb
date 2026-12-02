# typed: strict
# frozen_string_literal: true

require "fleet/contracts"

module Fleet
  module Workflows
    # Activity payloads that are not part of the shared contracts: inputs and outputs of the
    # brain, sandbox and control activities the AgentRunWorkflow executes by name. Every
    # struct round-trips through string-keyed hashes like the contracts do.
    module Payloads
      # One transcript row as the workflow produces it. The transcript activity assigns the
      # epoch-local sequence number and timestamp.
      class TranscriptEntry < T::Struct
        include Contracts::Serializable

        const :id, String
        const :role, String # user | assistant | tool
        const :content, String, default: ""
        const :tool_call_id, T.nilable(String), default: nil
        const :content_ref, T.nilable(String), default: nil
        const :tool_calls, T::Array[Contracts::ToolCall], default: []
      end

      # transcript.init
      class TranscriptInitInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :system_prompt, String
        const :trigger, Contracts::TriggerEvent
        const :task, T.nilable(String), default: nil
        const :skills, T::Array[Contracts::SkillRef], default: []
        # The taint the run starts with (State#trust, #tainted_by; ADR-0012), recorded as the
        # run's `taint.start` audit event.
        const :trust, T.nilable(String), default: nil
        const :tainted_by, T::Array[String], default: []
      end

      # transcript.append
      class TranscriptAppendInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :entries, T::Array[TranscriptEntry], default: []
      end

      # transcript.compact (brain queue, design §11.3): summarize the older turns of the
      # current epoch into a new epoch. `summary_model` writes the summary; `tools` size
      # the estimate of the new epoch.
      class TranscriptCompactInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :epoch, Integer
        const :turn, Integer
        const :keep_turns, Integer, default: 4
        const :summary_model, String, default: "default-fast"
        const :tools, T::Array[Contracts::ToolSchema], default: []
      end

      class TranscriptCompactOutput < T::Struct
        include Contracts::Serializable

        const :epoch, Integer # the epoch the model reads from now on
        const :tokens_before, Integer
        const :tokens_after, Integer
        const :summarized_messages, Integer, default: 0
        const :model_used, String, default: ""
        const :provider, String, default: ""
        const :cost_usd_micros, Integer, default: 0
      end

      # transcript.load_skill
      class LoadSkillInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :bundle_uri, String
        const :skill, Contracts::SkillRef
      end

      # String-valued result of transcript.load_skill, tool.read_more and memory.get.
      class TextOutput < T::Struct
        include Contracts::Serializable

        const :content, String, default: ""
        const :found, T::Boolean, default: true
      end

      # tool.read_more (sandbox queue)
      # tool.turn_end: the Fleet turn whose tool calls have all been answered.
      class TurnEndInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :turn, Integer
      end

      class ReadMoreInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :ref, String
        const :offset, Integer, default: 0
        const :max_bytes, Integer, default: 32_768
      end

      # memory.get / memory.set
      class MemoryInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :agent, Contracts::AgentRef
        const :op, String # get | set
        const :key, String
        const :value, T.nilable(String), default: nil
      end

      # registry.update_run
      class UpdateRunInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :changes, T::Hash[String, T.untyped], default: {}
      end

      # Statuses of a tool-call record (design §8.4). A call is `started` when it goes to the
      # sandbox and `awaiting_approval` while its approval is open; the rest are final.
      module ToolCallStatus
        STARTED = "started"
        AWAITING_APPROVAL = "awaiting_approval"
        FINISHED = "finished"
        DENIED = "denied"
        FAILED = "failed"
        FINAL = T.let([FINISHED, DENIED, FAILED].freeze, T::Array[String])
      end

      # findings.record: one report_findings call's findings, already normalized
      # (Fleet::Findings), keyed by the call's idempotency key.
      class FindingsInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :turn, Integer
        const :tool_call_id, String
        const :idempotency_key, String
        const :findings, T::Hash[String, T.untyped]
      end

      # One tool call as the workflow saw it, keyed by `run_id:turn:call_id`. The workflow
      # writes a call again as it moves on (started, then finished); the record converges.
      class ToolCallEntry < T::Struct
        include Contracts::Serializable

        MCP = "mcp"
        SCRIPTS = "scripts" # the source of scripts tools and the name of their server
        BUILTIN = "builtin"
        UNKNOWN = "unknown" # a name the plan does not declare

        const :turn, Integer
        const :call, Contracts::ToolCall
        const :idempotency_key, String
        const :source, String # mcp | scripts | shell | builtin | unknown
        const :server, T.nilable(String), default: nil # the MCP server, for mcp and scripts tools
        const :status, String
        const :result_status, T.nilable(String), default: nil
        const :decision, T.nilable(Contracts::PolicyDecision), default: nil
        const :approval_id, T.nilable(String), default: nil
        const :duration_ms, Integer, default: 0
        const :result_sha256, T.nilable(String), default: nil # of the result the model saw
        const :result_ref, T.nilable(String), default: nil    # blob of the full result, when offloaded
        const :credentials_used, T::Array[String], default: []
        # The start of the result the model saw, for the run page's live view (design §17);
        # not stored on the record.
        const :result_preview, T.nilable(String), default: nil
      end

      # registry.record_tool_calls
      class RecordToolCallsInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :calls, T::Array[ToolCallEntry], default: []
      end

      # registry.record_audit
      class RecordAuditInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :kind, String
        const :actor, String, default: "platform"
        const :detail, T::Hash[String, T.untyped], default: {}
      end

      # cost.record
      class CostRecordInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :turn, Integer
        const :agent, Contracts::AgentRef
        const :root_run_id, String
        const :provider, String
        const :model, String
        const :usage, Contracts::Usage
        const :cost_usd_micros, Integer
        const :latency_ms, Integer, default: 0
        const :trigger_source, String, default: ""
      end

      # notify.message (control queue)
      class NotifyMessageInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :kind, String # message (post_message: a new message) | progress (edited in place) | question | final
        const :text, String
        const :conversation, T.nilable(Contracts::Conversation), default: nil
        const :channel, T.nilable(String), default: nil
        const :idempotency_key, String
      end

      # approval.request (control queue)
      class ApprovalRequestInput < T::Struct
        include Contracts::Serializable

        const :request, Contracts::ApprovalRequest
        const :tool_name, String
        const :risk, String
      end
    end
  end
end

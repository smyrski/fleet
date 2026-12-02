# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/taint"
require "fleet/workflows/payloads"
require "fleet/workflows/subagent_payloads"

module Fleet
  module Workflows
    # Phases of the agent loop. Each phase maps to exactly one command from `next_step`.
    module Phase
      INIT = "init"                       # sandbox not started
      TRANSCRIPT = "transcript"           # sandbox up, transcript not initialised
      TURN = "turn"                       # ready for the next model call (budget checks happen here)
      LLM = "llm"                         # model call in flight
      TOOL_INVOKE = "tool_invoke"         # current call goes to the sandbox
      TOOL_BUILTIN = "tool_builtin"       # current call is a builtin backed by an activity
      APPROVAL_REQUEST = "approval_request"
      WAITING_APPROVAL = "waiting_approval"
      ASK_HUMAN = "ask_human"
      WAITING_HUMAN = "waiting_human"
      AUDIT = "audit"                     # an audit event to record before continuing
      APPEND = "append"                   # buffered transcript rows to flush
      TURN_END = "turn_end"               # the turn's sandbox calls are answered: tell OpenAPPA
      # Subagents (design §12): the OpenAPPA check of a spawn_subagent / await_subagents call,
      # the child's start, the wait for children (collecting each one's spend as it ends),
      # and the report of their answers to OpenAPPA before the model reads them.
      SUBAGENT_CHECK = "subagent_check"
      SUBAGENT_SPAWN = "subagent_spawn"
      WAITING_SUBAGENT = "waiting_subagent"
      SUBAGENT_RESULT = "subagent_result"
      COMPACT = "compact"                 # the transcript is being compacted into a new epoch
      FINISH = "finish"                   # outcome decided, not yet recorded
      STOP_SANDBOX = "stop_sandbox"
      DONE = "done"
    end

    # The whole mutable state of a run as the workflow holds it: small, serializable, and
    # carried across continue-as-new. Messages live in the registry, never here.
    class State < T::Struct
      include Contracts::Serializable

      prop :phase, String, default: Phase::INIT
      prop :turn, Integer, default: 0
      prop :tool_calls, Integer, default: 0
      prop :spend_usd_micros, Integer, default: 0
      prop :subagent_spend_usd_micros, Integer, default: 0
      prop :secondary_cap_usd_micros, T.nilable(Integer), default: nil
      prop :deadline_at, Float, default: 0.0 # epoch seconds on the workflow clock
      prop :sandbox, T.nilable(Contracts::SandboxStartOutput), default: nil
      prop :model, T.nilable(Contracts::ModelSpec), default: nil # set after a downgrade
      prop :pending_calls, T::Array[Contracts::ToolCall], default: []
      prop :approved, T::Boolean, default: false
      prop :approval_id, T.nilable(String), default: nil
      prop :approval_token, T.nilable(String), default: nil # the approved call's, until it runs
      prop :pending_approval, T.nilable(Contracts::ApprovalRequest), default: nil
      prop :question, T.nilable(String), default: nil
      prop :results, T::Array[Payloads::TranscriptEntry], default: []
      prop :queued_messages, T::Array[Payloads::TranscriptEntry], default: []
      prop :pending_audit, T.nilable(Payloads::RecordAuditInput), default: nil
      prop :pending_decision, T.nilable(Contracts::ApprovalDecision), default: nil
      prop :recent_calls, T::Array[String], default: []
      prop :call_records, T::Array[Payloads::ToolCallEntry], default: [] # not yet written to the registry
      prop :turn_end_due, T::Boolean, default: false # the sandbox ran a call this turn (tool.turn_end)
      prop :actions_taken, T::Array[String], default: []
      # Taint (design §16, TaintGate): the run's trust rank and the untrusted inputs, for
      # approvals to name. A run starts at the plan's start rank with its trigger as the
      # first input (Taint.initial, ADR-0012); nil, the chain's top, only under a plan built
      # before runs started untrusted and before a call read untrusted data.
      prop :trust, T.nilable(String), default: nil
      prop :tainted_by, T::Array[String], default: []
      prop :last_text, String, default: ""
      prop :cancel_requested, T::Boolean, default: false
      prop :paused, T::Boolean, default: false
      prop :final_turn, T.nilable(String), default: nil # cancel | deadline | budget
      prop :final_turn_done, T::Boolean, default: false
      prop :exhausted, T.nilable(String), default: nil  # max_usd | max_turns | max_tool_calls
      prop :outcome, T.nilable(Contracts::RunOutcome), default: nil
      prop :continued_at_turn, Integer, default: 0
      prop :continue_requested, T::Boolean, default: false # continue-as-new at the next turn boundary
      prop :seq, Integer, default: 0 # counter for workflow-generated ids
      # Context management (design §11.3): the running token estimate of the current epoch,
      # the model's context window once the brain reported it, and the last compaction.
      prop :epoch, Integer, default: 0
      prop :context_tokens, Integer, default: 0
      prop :context_window, T.nilable(Integer), default: nil
      prop :compacted_at_turn, T.nilable(Integer), default: nil
      prop :compaction, T.nilable(Payloads::TranscriptCompactOutput), default: nil # awaiting its audit event
      # Subagents (design §12): the children this run started and has not reported yet, the
      # spawn or await call in progress, and the counters behind max_total and child run ids.
      prop :subagents, T::Array[Payloads::SubagentHandle], default: []
      prop :subagents_spawned, Integer, default: 0
      prop :subagent_seq, Integer, default: 0
      prop :spawn, T.nilable(Payloads::SpawnRequest), default: nil
      prop :awaiting, T::Array[String], default: [] # child run ids the current call waits for
      prop :subagent_reply, T.nilable(String), default: nil # the current call's answer, before OpenAPPA
      prop :subagent_check, T.nilable(Contracts::PolicyDecision), default: nil # OpenAPPA's allowance of that call
      # The latest report_findings (Fleet::Findings, normalized), for the write-up (design §9.7).
      prop :findings, T.nilable(T::Hash[String, T.untyped]), default: nil

      extend T::Sig

      WAITING_PHASES = T.let([Phase::WAITING_APPROVAL, Phase::WAITING_HUMAN, Phase::WAITING_SUBAGENT].freeze,
                             T::Array[String])
      LIVE = T.let([Payloads::SubagentHandle::RUNNING, Payloads::SubagentHandle::FINISHED].freeze, T::Array[String])

      # A new run's state: its wallclock deadline, and the taint it starts with (its
      # trigger's, or what a subagent inherited).
      sig { params(input: Contracts::RunInput, now: Float).returns(State) }
      def self.initial(input, now)
        trust, tainted_by = Taint.initial(input.plan.taint, input)
        new(deadline_at: now + input.plan.budget.max_wallclock_seconds, trust: trust, tainted_by: tainted_by)
      end

      sig { returns(T::Boolean) }
      def waiting?
        WAITING_PHASES.include?(phase) || (phase == Phase::TURN && paused)
      end

      # The `status` query payload.
      sig { params(run_id: String).returns(T::Hash[String, T.untyped]) }
      def status(run_id)
        {
          "run_id" => run_id, "phase" => phase, "turn" => turn, "tool_calls" => tool_calls,
          "spend_usd_micros" => total_spend_usd_micros, "pending_approval_id" => pending_approval&.id,
          "waiting_reason" => (if waiting?
                                 paused ? "paused" : phase
                               end),
          "paused" => paused, "cancel_requested" => cancel_requested, "sandbox_id" => sandbox&.sandbox_id,
          "epoch" => epoch, "context_tokens" => context_tokens,
          "subagents" => subagents.map { |h| { "run_id" => h.run_id, "agent" => h.agent, "status" => h.status } }
        }
      end

      sig { returns(String) }
      def next_id
        self.seq += 1
        seq.to_s
      end

      sig { returns(Integer) }
      def total_spend_usd_micros
        spend_usd_micros + subagent_spend_usd_micros
      end

      # Children whose workflow is running or whose spend is not collected yet.
      sig { returns(T::Array[Payloads::SubagentHandle]) }
      def live_subagents
        subagents.select { |h| LIVE.include?(h.status) }
      end

      # The budget held for those children (design §12: the parent reserves a child's cap
      # until the child's actual spend is collected).
      sig { returns(Integer) }
      def subagent_reserved_usd_micros
        live_subagents.sum(0, &:reserved_usd_micros)
      end

      # Decide the run's outcome and move to FINISH. Counters are filled from state.
      sig { params(status: String, summary: String, actions: T.nilable(T::Array[String])).void }
      def finish!(status:, summary:, actions: nil)
        self.outcome = Contracts::RunOutcome.new(
          status: status, summary: summary, actions_taken: actions || actions_taken,
          spend_usd_micros: total_spend_usd_micros, turns: turn, tool_calls: tool_calls, trust: trust,
          tainted_by: tainted_by
        )
        self.phase = Phase::FINISH
      end

      # The current call has run (or failed): its approval, and the approval token that came
      # with it, are spent.
      sig { void }
      def approval_spent!
        self.approved = false
        self.approval_id = nil
        self.approval_token = nil
      end
    end
  end
end

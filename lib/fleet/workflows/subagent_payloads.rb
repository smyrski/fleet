# typed: strict
# frozen_string_literal: true

require "fleet/contracts"

module Fleet
  module Workflows
    module Payloads
      # subagent.prepare (brain queue, design §12): resolve the named agent's deployed
      # version, derive the child's plan (the intersection with the parent's, the carved
      # budget, the parent's approvers), and create the child's pending run row. Idempotent
      # on `child_run_id`.
      class SubagentPrepareInput < T::Struct
        include Contracts::Serializable

        const :parent, Contracts::RunInput
        const :child_run_id, String
        const :agent, Contracts::AgentRef
        const :task, String
        const :context, T::Hash[String, T.untyped], default: {}
        # The parent's carve: min(parent remaining x budget_share, the model's budget_usd).
        # The child's own `max_usd` lowers it further.
        const :max_usd_micros, Integer
        const :max_wallclock_seconds, Integer # at most the parent's remaining wallclock
        # The parent's OpenAPPA-checked spawn call, `<parent run>:<turn>:<call id>` (its
        # tool-call idempotency key); the child refuses to start without one.
        const :spawn_binding, String
        const :trust, T.nilable(String), default: nil # the parent's taint, which the child starts with
        const :tainted_by, T::Array[String], default: []
      end

      class SubagentPrepareOutput < T::Struct
        include Contracts::Serializable

        const :run_input, Contracts::RunInput
        const :workflow_id, String
      end

      # subagent.collect (brain queue): the closing record of a child that ended, read from
      # the registry so a canceled or failed child is settled like a finished one.
      class SubagentCollectInput < T::Struct
        include Contracts::Serializable

        const :run_id, String
      end

      class SubagentCollectOutput < T::Struct
        include Contracts::Serializable

        const :status, String
        const :summary, String, default: ""
        const :actions_taken, T::Array[String], default: []
        const :spend_usd_micros, Integer, default: 0 # the ledger total of the child and its descendants
        const :trust, T.nilable(String), default: nil # the child's taint when it ended
        const :tainted_by, T::Array[String], default: []
      end

      # tool.builtin_result (sandbox queue): the content a workflow-run builtin produced,
      # reported to OpenAPPA as the call's tool_result before the model reads it.
      class BuiltinResultInput < T::Struct
        include Contracts::Serializable

        const :invoke, Contracts::ToolInvokeInput
        const :content, String
      end

      # A validated `spawn_subagent` call waiting for its check and its child (design §12).
      class SpawnRequest < T::Struct
        include Contracts::Serializable

        const :call_id, String
        const :agent, Contracts::AgentRef
        const :task, String
        const :context, T::Hash[String, T.untyped], default: {}
        const :max_usd_micros, Integer
        const :max_wallclock_seconds, Integer
        const :wait, T::Boolean, default: true
        const :child_run_id, String
        prop :spawn_binding, T.nilable(String), default: nil

        extend T::Sig

        # subagent.prepare's input once the check bound the spawn; the child starts with
        # the parent's taint (SubagentTaint).
        sig do
          params(parent: Contracts::RunInput, trust: T.nilable(String), tainted_by: T::Array[String])
            .returns(SubagentPrepareInput)
        end
        def prepare_input(parent, trust, tainted_by)
          SubagentPrepareInput.new(parent: parent, child_run_id: child_run_id, agent: agent, task: task,
                                   context: context, max_usd_micros: max_usd_micros,
                                   max_wallclock_seconds: max_wallclock_seconds,
                                   spawn_binding: T.must(spawn_binding), trust: trust, tainted_by: tainted_by)
        end
      end

      # A child run as its parent tracks it. RUNNING until its workflow ends, FINISHED until
      # its spend is collected from the registry, COLLECTED until its answer reaches the
      # parent's model (RETURNED). A finished child that nobody awaited stays COLLECTED.
      class SubagentHandle < T::Struct
        include Contracts::Serializable

        RUNNING = "running"
        FINISHED = "finished"
        COLLECTED = "collected"
        RETURNED = "returned"

        # How far its stop was escalated: "" (none), graceful (the `cancel` signal: one
        # summarizing turn), hard (Temporal cancellation), abandoned (left to the reaper).
        GRACEFUL = "graceful"
        HARD = "hard"
        ABANDONED = "abandoned"

        const :run_id, String
        const :workflow_id, String
        const :agent, String # team/name
        const :call_id, String # the spawn_subagent call
        const :reserved_usd_micros, Integer
        prop :status, String, default: RUNNING
        prop :stop, String, default: ""
        prop :stop_at, Float, default: 0.0 # workflow clock, epoch seconds
        prop :outcome, T.nilable(SubagentCollectOutput), default: nil
        prop :error, T.nilable(String), default: nil # why the child workflow did not complete
      end
    end
  end
end

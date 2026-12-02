# typed: strict
# frozen_string_literal: true

require "temporalio/retry_policy"
require "fleet/contracts"

module Fleet
  module Workflows
    # Names, task queues, timeouts and retry policies of every activity the
    # AgentRunWorkflow executes (design §8.4). Activities are executed by name so the
    # brain, control and sandbox workers can implement them independently.
    module ActivityCatalog
      extend T::Sig

      BRAIN_QUEUE = "brain"
      CONTROL_QUEUE = "control"

      LLM_COMPLETE = "llm.complete"
      TRANSCRIPT_INIT = "transcript.init"
      TRANSCRIPT_APPEND = "transcript.append"
      TRANSCRIPT_LOAD_SKILL = "transcript.load_skill"
      TRANSCRIPT_COMPACT = "transcript.compact"
      REGISTRY_UPDATE_RUN = "registry.update_run"
      REGISTRY_RECORD_AUDIT = "registry.record_audit"
      REGISTRY_RECORD_TOOL_CALLS = "registry.record_tool_calls"
      MEMORY_GET = "memory.get"
      MEMORY_SET = "memory.set"
      FINDINGS_RECORD = "findings.record"
      COST_RECORD = "cost.record"
      TOOL_INVOKE = "tool.invoke"
      TOOL_READ_MORE = "tool.read_more"
      TOOL_TURN_END = "tool.turn_end"
      # OpenAPPA hook events for a builtin the workflow runs itself (spawn_subagent,
      # await_subagents): the call before it runs, its result before the model reads it.
      TOOL_BUILTIN_CALL = "tool.builtin_call"
      TOOL_BUILTIN_RESULT = "tool.builtin_result"
      SUBAGENT_PREPARE = "subagent.prepare"
      SUBAGENT_COLLECT = "subagent.collect"
      SANDBOX_START = "sandbox.start"
      SANDBOX_STOP = "sandbox.stop"
      NOTIFY_MESSAGE = "notify.message"
      APPROVAL_REQUEST = "approval.request"
      APPROVAL_RECORD_DECISION = "approval.record_decision"

      # The ApplicationError type llm.complete fails with when the provider rejects the
      # request as longer than the model's context; the workflow compacts and retries.
      CONTEXT_LENGTH_ERROR = "ContextLengthExceeded"

      BRAIN_ACTIVITIES = T.let(
        [LLM_COMPLETE, TRANSCRIPT_INIT, TRANSCRIPT_APPEND, TRANSCRIPT_LOAD_SKILL, TRANSCRIPT_COMPACT,
         REGISTRY_UPDATE_RUN, REGISTRY_RECORD_AUDIT, REGISTRY_RECORD_TOOL_CALLS, MEMORY_GET, MEMORY_SET,
         FINDINGS_RECORD, COST_RECORD, SUBAGENT_PREPARE, SUBAGENT_COLLECT].freeze, T::Array[String]
      )
      CONTROL_ACTIVITIES = T.let([SANDBOX_START, SANDBOX_STOP, NOTIFY_MESSAGE, APPROVAL_REQUEST,
                                  APPROVAL_RECORD_DECISION].freeze, T::Array[String])
      SANDBOX_ACTIVITIES = T.let([TOOL_INVOKE, TOOL_READ_MORE, TOOL_TURN_END, TOOL_BUILTIN_CALL,
                                  TOOL_BUILTIN_RESULT].freeze, T::Array[String])

      # Options for one execute_activity call.
      class Spec < T::Struct
        const :name, String
        const :task_queue, String
        const :start_to_close_timeout, Float
        const :heartbeat_timeout, T.nilable(Float), default: nil
        const :schedule_to_close_timeout, T.nilable(Float), default: nil
        const :retry_policy, Temporalio::RetryPolicy

        extend T::Sig

        sig { returns(T::Hash[Symbol, T.untyped]) }
        def to_options
          { task_queue: task_queue, start_to_close_timeout: start_to_close_timeout,
            schedule_to_close_timeout: schedule_to_close_timeout, heartbeat_timeout: heartbeat_timeout,
            retry_policy: retry_policy }
        end
      end

      # Retry on 429/5xx with backoff, at most 6 attempts; 4xx are raised non-retryable by the brain.
      LLM_RETRY = Temporalio::RetryPolicy.new(initial_interval: 2.0, backoff_coefficient: 2.0,
                                              max_interval: 60.0, max_attempts: 6)
      DEFAULT_RETRY = Temporalio::RetryPolicy.new(initial_interval: 1.0, backoff_coefficient: 2.0,
                                                  max_interval: 30.0, max_attempts: 5)
      READ_TOOL_RETRY = Temporalio::RetryPolicy.new(initial_interval: 1.0, backoff_coefficient: 2.0,
                                                    max_interval: 30.0, max_attempts: 3)
      NO_RETRY = Temporalio::RetryPolicy.new(max_attempts: 1)
      # The brain heartbeats llm.complete every 5 seconds (Brain::Activities::LlmComplete).
      LLM_HEARTBEAT_TIMEOUT = 30.0
      SANDBOX_START_RETRY = Temporalio::RetryPolicy.new(initial_interval: 5.0, max_attempts: 2)

      sig { params(run_id: String).returns(String) }
      def self.sandbox_queue(run_id)
        "sandbox-#{run_id}"
      end

      # Spec for a non-tool activity.
      sig { params(name: String, run_id: String).returns(Spec) }
      def self.spec(name, run_id:)
        case name
        # llm.complete heartbeats while the provider call is in flight (HEARTBEAT_SECONDS
        # apart), so a brain that dies mid-stream is retried after this, not after 5m.
        when LLM_COMPLETE
          Spec.new(name: name, task_queue: BRAIN_QUEUE, start_to_close_timeout: 300.0,
                   heartbeat_timeout: LLM_HEARTBEAT_TIMEOUT, retry_policy: LLM_RETRY)
        when TRANSCRIPT_COMPACT
          Spec.new(name: name, task_queue: BRAIN_QUEUE, start_to_close_timeout: 300.0, retry_policy: LLM_RETRY)
        when SANDBOX_START then Spec.new(name: name, task_queue: CONTROL_QUEUE, start_to_close_timeout: 600.0,
                                         retry_policy: SANDBOX_START_RETRY)
        when SANDBOX_STOP then Spec.new(name: name, task_queue: CONTROL_QUEUE, start_to_close_timeout: 300.0,
                                        retry_policy: DEFAULT_RETRY)
        when NOTIFY_MESSAGE, APPROVAL_REQUEST, APPROVAL_RECORD_DECISION
          Spec.new(name: name, task_queue: CONTROL_QUEUE, start_to_close_timeout: 60.0, retry_policy: DEFAULT_RETRY)
        when TOOL_READ_MORE, TOOL_BUILTIN_CALL, TOOL_BUILTIN_RESULT
          Spec.new(name: name, task_queue: sandbox_queue(run_id), start_to_close_timeout: 60.0,
                   retry_policy: READ_TOOL_RETRY)
        # Bounded from scheduling too: a turn's end must never wait on a sandbox that is gone.
        when TOOL_TURN_END
          Spec.new(name: name, task_queue: sandbox_queue(run_id), start_to_close_timeout: 30.0,
                   schedule_to_close_timeout: 60.0, retry_policy: READ_TOOL_RETRY)
        else Spec.new(name: name, task_queue: BRAIN_QUEUE, start_to_close_timeout: 60.0, retry_policy: DEFAULT_RETRY)
        end
      end

      # Spec for tool.invoke: per-tool timeout from the catalog, heartbeats, and retries only
      # for idempotent tools (design §8.4).
      sig { params(run_id: String, tool: Contracts::ToolSchema).returns(Spec) }
      def self.tool_spec(run_id:, tool:)
        Spec.new(name: TOOL_INVOKE, task_queue: sandbox_queue(run_id),
                 start_to_close_timeout: tool.timeout_seconds.to_f + 30.0, heartbeat_timeout: 30.0,
                 retry_policy: tool.idempotent ? READ_TOOL_RETRY : NO_RETRY)
      end
    end
  end
end

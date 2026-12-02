# typed: strict
# frozen_string_literal: true

require "digest"
require "fleet/contracts"
require "fleet/findings"
require "fleet/workflows/payloads"
require "fleet/workflows/state"

module Fleet
  module Workflows
    # Shared helpers for recording a tool result against the current pending call. Every
    # result also buffers a tool-call record in the state; the executor writes buffered
    # records to the registry before its next command (registry.record_tool_calls).
    module Results
      extend T::Sig

      NEXT = :next # the call completed synchronously; look at the next one
      STOP = :stop # the call needs an activity or a wait

      Status = Payloads::ToolCallStatus
      Kind = Payloads::ToolCallEntry

      # How a call was handled, apart from the content the model sees.
      class Detail < T::Struct
        const :status, String
        const :result_status, T.nilable(String), default: nil
        const :decision, T.nilable(Contracts::PolicyDecision), default: nil
        const :approval_id, T.nilable(String), default: nil
        const :duration_ms, Integer, default: 0
        const :credentials_used, T::Array[String], default: []
      end

      # How much of a result the live view gets (the transcript has all of it).
      PREVIEW_CHARS = 2_000

      ERROR = "error"
      OK = "ok"
      FAILED = Detail.new(status: Status::FAILED, result_status: ERROR)
      FINISHED = Detail.new(status: Status::FINISHED, result_status: OK)

      sig { params(state: State).returns(Contracts::ToolCall) }
      def self.current_call(state)
        T.must(state.pending_calls.first)
      end

      # The call as the tool invocation sends it: the tool's pinned arguments merged in and,
      # for a write-up, the run's findings.
      sig do
        params(call: Contracts::ToolCall, tool: Contracts::ToolSchema,
               findings: T.nilable(T::Hash[String, T.untyped])).returns(Contracts::ToolCall)
      end
      def self.invocation(call, tool, findings)
        arguments = Findings.for_tool(tool.name, call.arguments.merge(tool.pinned_arguments), findings)
        Contracts::ToolCall.new(id: call.id, name: call.name, arguments: arguments)
      end

      # Pops the current call, buffers its transcript row and its tool-call record.
      sig do
        params(state: State, input: Contracts::RunInput, content: String, detail: Detail,
               content_ref: T.nilable(String)).void
      end
      def self.complete!(state, input, content, detail, content_ref: nil)
        run_id = input.run_id
        call = T.must(state.pending_calls.shift)
        state.results << Payloads::TranscriptEntry.new(
          id: "#{run_id}:#{state.turn}:#{call.id}:result", role: "tool", content: content,
          tool_call_id: call.id, content_ref: content_ref
        )
        record!(state, input, call, detail, content: content, content_ref: content_ref)
      end

      # An immediate result is an error unless a detail says otherwise (a policy denial).
      sig { params(state: State, input: Contracts::RunInput, content: String, detail: Detail).returns(Symbol) }
      def self.immediate(state, input, content, detail = FAILED)
        complete!(state, input, content, detail)
        NEXT
      end

      # The record of a call the sandbox answered: the sandbox's own (OpenAPPA) decision when
      # it made one, otherwise the YAML policy's.
      sig do
        params(output: Contracts::ToolInvokeOutput, policy: Contracts::PolicyDecision,
               approval_id: T.nilable(String)).returns(Detail)
      end
      def self.invoked(output, policy, approval_id)
        denied = output.status == Contracts::ToolStatus::DENIED
        Detail.new(status: denied ? Status::DENIED : Status::FINISHED, result_status: denied ? nil : output.status,
                   decision: output.decision || policy, approval_id: approval_id, duration_ms: output.duration_ms,
                   credentials_used: output.credentials_used)
      end

      # Buffers a tool-call record for `call` in the current turn: what kind of tool it is
      # and, for MCP and scripts tools, the server that answers it.
      sig do
        params(state: State, input: Contracts::RunInput, call: Contracts::ToolCall, detail: Detail,
               content: T.nilable(String), content_ref: T.nilable(String)).void
      end
      def self.record!(state, input, call, detail, content: nil, content_ref: nil) # rubocop:disable Metrics/ParameterLists
        source, server = kind_of(input.plan, call.name)
        state.call_records << Payloads::ToolCallEntry.new(
          turn: state.turn, call: call, idempotency_key: "#{input.run_id}:#{state.turn}:#{call.id}",
          source: source, server: server, status: detail.status, result_status: detail.result_status,
          decision: detail.decision, approval_id: detail.approval_id, duration_ms: detail.duration_ms,
          result_sha256: content && Digest::SHA256.hexdigest(content), result_ref: content_ref,
          credentials_used: detail.credentials_used, result_preview: content&.slice(0, PREVIEW_CHARS)
        )
      end

      # [source, server] of a tool by name. `finish` is a builtin even when the plan omits
      # it; any other name outside the plan is an unknown tool.
      sig { params(plan: Contracts::RunPlan, name: String).returns([String, T.nilable(String)]) }
      def self.kind_of(plan, name)
        tool = plan.tools.find { |t| t.name == name }
        return [name == "finish" ? Kind::BUILTIN : Kind::UNKNOWN, nil] if tool.nil?

        case tool.source
        when Kind::MCP then [tool.source, tool.server]
        when Kind::SCRIPTS then [tool.source, Kind::SCRIPTS]
        else [tool.source, nil]
        end
      end
    end
  end
end

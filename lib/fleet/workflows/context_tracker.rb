# typed: strict
# frozen_string_literal: true

require "json"
require "fleet/contracts"
require "fleet/workflows/payloads"
require "fleet/workflows/state"
require "fleet/workflows/token_estimate"

module Fleet
  module Workflows
    # Keeps State's running estimate of the current epoch (design §11.3) and consumes the
    # result of a compaction. Pure over State; the Boundary decides when to compact.
    class ContextTracker
      extend T::Sig

      sig { params(input: Contracts::RunInput, state: State).void }
      def initialize(input, state)
        @input = input
        @state = state
      end

      # The first epoch: system prompt, the trigger message and the tool definitions.
      sig { void }
      def initialized!
        plan = @input.plan
        first = [@input.task.to_s, JSON.generate(@input.trigger.payload)].join
        @state.context_tokens = TokenEstimate.text(plan.system_prompt) + TokenEstimate.text(first) +
                                TokenEstimate.tools(plan.tools)
      end

      # The provider's usage is the ground truth for the prompt it just read; without it
      # (fixtures, providers that report nothing) the estimate grows by the reply.
      sig { params(output: Contracts::LlmCompleteOutput).void }
      def llm_completed!(output)
        usage = output.usage
        prompt = usage.input_tokens + usage.cached_tokens + usage.cache_creation_tokens
        reply = TokenEstimate.text(output.text) + TokenEstimate.calls(output.tool_calls)
        @state.context_tokens = prompt.positive? ? prompt + usage.output_tokens : @state.context_tokens + reply
        @state.context_window = output.context_window if output.context_window
      end

      sig { params(entries: T::Array[Payloads::TranscriptEntry]).void }
      def appended!(entries)
        @state.context_tokens += entries.sum { |entry| TokenEstimate.entry(entry) }
      end

      # transcript.compact wrote a new epoch: adopt its estimate, charge the summary call,
      # and queue the audit event (`transcript.compacted`). An epoch that did not move had
      # nothing to fold, which counts as a failed attempt.
      sig { params(output: Payloads::TranscriptCompactOutput, context_window: Integer).void }
      def compacted!(output, context_window:)
        return failed! if output.epoch == @state.epoch

        before = @state.context_tokens
        @state.epoch = output.epoch
        @state.context_tokens = output.tokens_after
        @state.compacted_at_turn = @state.turn
        @state.spend_usd_micros += output.cost_usd_micros
        @state.compaction = output
        @state.pending_audit = Payloads::RecordAuditInput.new(
          run_id: @input.run_id, kind: "transcript.compacted",
          detail: { "turn" => @state.turn, "epoch" => output.epoch, "tokens_before_estimate" => before,
                    "tokens_before" => output.tokens_before, "tokens_after" => output.tokens_after,
                    "context_window" => context_window, "summarized_messages" => output.summarized_messages,
                    "model" => output.model_used, "provider" => output.provider,
                    "cost_usd_micros" => output.cost_usd_micros }
        )
        @state.phase = Phase::AUDIT
      end

      # The run goes on uncompacted (the failure is in the activity's own log). The next
      # attempt waits for the usual turn gap unless the request would not fit, in which
      # case the boundary ends the run (Boundary#context_phase).
      sig { void }
      def failed!
        @state.compacted_at_turn = @state.turn
        @state.phase = Phase::TURN
      end

      # After the audit event the run continues as new on the new epoch.
      sig { void }
      def audited!
        @state.compaction = nil
        @state.pending_audit = nil
        @state.continue_requested = true
        @state.phase = Phase::TURN
      end
    end
  end
end

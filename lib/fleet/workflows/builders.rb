# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/workflows/boundary"
require "fleet/workflows/builtins"
require "fleet/workflows/commands"
require "fleet/workflows/state"

module Fleet
  module Workflows
    # Builds the lifecycle commands (sandbox, transcript, model call, finish) from the run
    # input and state.
    class Builders
      extend T::Sig

      sig { params(input: Contracts::RunInput, state: State, boundary: Boundary, builtins: Builtins).void }
      def initialize(input, state, boundary, builtins)
        @input = input
        @state = state
        @boundary = boundary
        @builtins = builtins
      end

      # The run's first command. A subagent run that does not carry its parent's spawn
      # binding refuses to start (design §12): it finishes failed without a sandbox.
      sig { returns(T.any(Commands::StartSandbox, Commands::Finish)) }
      def start
        lineage = @input.lineage
        return start_sandbox unless lineage.depth.positive? && lineage.spawn_binding.nil?

        @state.finish!(status: Contracts::RunStatus::FAILED,
                       summary: "refused: a subagent run must carry its parent's spawn binding")
        finish(T.must(@state.outcome))
      end

      sig { returns(Commands::StartSandbox) }
      def start_sandbox
        Commands::StartSandbox.new(input: Contracts::SandboxStartInput.new(
          run_id: @input.run_id, plan: plan, bundle_uri: @input.bundle_uri, task_queue: "sandbox-#{@input.run_id}",
          wallclock_seconds: plan.budget.max_wallclock_seconds
        ))
      end

      sig { returns(Commands::StopSandbox) }
      def stop_sandbox
        sandbox = T.must(@state.sandbox)
        Commands::StopSandbox.new(input: Contracts::SandboxStopInput.new(
          run_id: @input.run_id, sandbox_id: sandbox.sandbox_id, vault_token_accessor: sandbox.vault_token_accessor,
          mode: sandbox.mode
        ))
      end

      sig { returns(Commands::InitTranscript) }
      def init_transcript
        Commands::InitTranscript.new(input: Payloads::TranscriptInitInput.new(
          run_id: @input.run_id, system_prompt: plan.system_prompt, trigger: @input.trigger, task: @input.task,
          skills: plan.skills, trust: @state.trust, tainted_by: @state.tainted_by
        ))
      end

      # A final turn still carries the tools: they are part of the cached prefix, and the
      # brain forbids calls with tool_choice none instead (design §11.2).
      sig { returns(Commands::CallLlm) }
      def call_llm
        Commands::CallLlm.new(input: Contracts::LlmCompleteInput.new(
          run_id: @input.run_id, turn: @state.turn + 1, model: @boundary.current_model, tools: plan.tools,
          budget_remaining_usd_micros: @boundary.remaining_usd_micros, no_tools_final_turn: !@state.final_turn.nil?
        ))
      end

      sig { params(options: Boundary::Options).returns(Commands::Compact) }
      def compact(options)
        Commands::Compact.new(input: Payloads::TranscriptCompactInput.new(
          run_id: @input.run_id, epoch: @state.epoch, turn: @state.turn, keep_turns: options.compact_keep_turns,
          summary_model: options.compact_model, tools: plan.tools
        ))
      end

      sig { returns(Commands::AppendTranscript) }
      def append_transcript
        Commands::AppendTranscript.new(input: Payloads::TranscriptAppendInput.new(run_id: @input.run_id,
                                                                                  entries: @state.results))
      end

      sig { params(outcome: Contracts::RunOutcome).returns(Commands::Finish) }
      def finish(outcome)
        changes = { "status" => outcome.status, "outcome" => outcome.to_h, "turns" => outcome.turns,
                    "tool_calls" => outcome.tool_calls, "spend_usd_micros" => outcome.spend_usd_micros }
        notify = T.let(nil, T.nilable(Payloads::NotifyMessageInput))
        if !@input.quiet && (@input.trigger.conversation || plan.output_channel)
          notify = @builtins.notify_input("final", "Run #{outcome.status}: #{outcome.summary}", "final")
        end
        Commands::Finish.new(outcome: outcome, notify: notify,
                             update: Payloads::UpdateRunInput.new(run_id: @input.run_id, changes: changes))
      end

      private

      sig { returns(Contracts::RunPlan) }
      def plan
        @input.plan
      end
    end
  end
end

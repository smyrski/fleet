# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/workflows/state"

module Fleet
  module Workflows
    # Turn-boundary checks (design §13, §11.3): budget caps, `on_exhausted` behaviour,
    # graceful cancel, wallclock deadline, the continue-as-new cadence and the context
    # compaction trigger. Pure over State.
    class Boundary
      extend T::Sig

      # Used until the brain reports the model's real window (design §11.3).
      DEFAULT_CONTEXT_WINDOW = 200_000

      class Options < T::Struct
        include Contracts::Serializable

        const :continue_every, Integer, default: 40 # turns between continue-as-new
        const :continue_history_events, Integer, default: 10_000 # history events that force continue-as-new
        const :cheap_alias, T.nilable(String), default: "default-cheap"
        const :downgrade_extra_percent, Integer, default: 25 # secondary cap after a downgrade, % of max_usd
        # Compaction: trigger when the epoch's estimate exceeds this percentage of the window
        # minus the output reserve (100 is the design's "would not fit" point); keep the last
        # N raw turns; below that point at most once per `compact_min_turn_gap` turns, since
        # each one rewrites the cached transcript prefix (design §11.2). A request that would
        # not fit compacts regardless of the gap (Boundary#context_phase).
        const :compact_threshold_percent, Integer, default: 100
        const :compact_keep_turns, Integer, default: 4
        const :compact_min_turn_gap, Integer, default: 10
        const :compact_model, String, default: "default-fast" # writes the summary
        const :context_window, T.nilable(Integer), default: nil        # operator override
        const :output_reserve_tokens, T.nilable(Integer), default: nil # default: the model's max_output_tokens
        # How long a stopping subagent gets before its stop is escalated (design §12).
        const :subagent_stop_grace_seconds, Float, default: 120.0
      end

      sig { params(input: Contracts::RunInput, state: State, options: Options, clock: T.proc.returns(Float)).void }
      def initialize(input, state, options, clock)
        @input = input
        @state = state
        @options = options
        @clock = clock
        @history_events = T.let(0, Integer)
        @continue_suggested = T.let(false, T::Boolean)
      end

      # The executor reports the execution's history before every step. Not part of State:
      # a continued run starts with a fresh history.
      sig { params(events: Integer, suggested: T::Boolean).void }
      def observe_history(events:, suggested:)
        @history_events = events
        @continue_suggested = suggested
      end

      sig { returns(Float) }
      def remaining_seconds
        [@state.deadline_at - @clock.call, 0.0].max
      end

      sig { returns(Integer) }
      def cap_usd_micros
        @state.secondary_cap_usd_micros || @input.plan.budget.max_usd_micros
      end

      # What the run may still spend itself: the cap less its spend (its collected
      # children's included) and what it holds for children still running (design §12).
      sig { returns(Integer) }
      def remaining_usd_micros
        [cap_usd_micros - @state.total_spend_usd_micros - @state.subagent_reserved_usd_micros, 0].max
      end

      sig { returns(Contracts::ModelSpec) }
      def current_model
        @state.model || @input.plan.model
      end

      sig { returns(T::Hash[String, T.untyped]) }
      def cost
        { "spend_usd_micros" => @state.total_spend_usd_micros,
          "subagent_spend_usd_micros" => @state.subagent_spend_usd_micros,
          "subagent_reserved_usd_micros" => @state.subagent_reserved_usd_micros, "cap_usd_micros" => cap_usd_micros,
          "remaining_usd_micros" => remaining_usd_micros, "turns" => @state.turn,
          "max_turns" => @input.plan.budget.max_turns, "model" => current_model.primary,
          "context_tokens" => @state.context_tokens, "context_budget" => context_budget, "epoch" => @state.epoch }
      end

      # Applies the boundary rules; may set the final-turn marker, downgrade the model or
      # finish the run.
      sig { void }
      def evaluate!
        if @state.final_turn
          @state.finish!(status: final_status, summary: @state.last_text) if @state.final_turn_done
          return
        end
        if @state.cancel_requested
          @state.final_turn = "cancel"
        elsif remaining_seconds <= 0.0
          @state.final_turn = "deadline"
        else
          reason = exhausted_reason
          handle_exhaustion!(reason) if reason
        end
      end

      # Every `continue_every` turns, or sooner when the history is large (design §8.3). Never
      # while a child runs or is unsettled: continue-as-new closes this execution, and parent
      # close policy TERMINATE would kill the children with it.
      sig { returns(T::Boolean) }
      def continue_due?
        turn = @state.turn
        return false if @state.continued_at_turn == turn || @state.live_subagents.any?

        history_large = @continue_suggested || @history_events >= @options.continue_history_events
        history_large || (turn.positive? && (turn % @options.continue_every).zero?)
      end

      sig { returns(State) }
      def carried_state
        carried = State.from_hash(@state.to_h)
        carried.continued_at_turn = @state.turn
        carried.continue_requested = false
        carried
      end

      # ---- context management (design §11.3) ----------------------------------------

      # The operator override, else the window the brain last reported for the model in use.
      sig { returns(Integer) }
      def context_window
        @options.context_window || @state.context_window || DEFAULT_CONTEXT_WINDOW
      end

      # The most the epoch may occupy and still fit: the window minus the output reserve.
      sig { returns(Integer) }
      def context_limit
        reserve = @options.output_reserve_tokens || current_model.params.max_output_tokens
        [context_window - reserve, 0].max
      end

      # Tokens the current epoch may occupy before compaction triggers.
      sig { returns(Integer) }
      def context_budget
        context_limit * @options.compact_threshold_percent / 100
      end

      # Where the turn goes once the boundary checks passed: the model call, a compaction,
      # or FINISH when the next request cannot fit. Over the soft budget, compaction waits
      # for `compact_min_turn_gap` turns (each one costs a prompt-cache rebuild). Over the
      # hard limit the request would be rejected, so the gap is ignored; one attempt per
      # turn, and if the epoch still does not fit after it (compaction failed or folded
      # too little) the run fails rather than send a request that cannot fit.
      sig { returns(String) }
      def context_phase
        tokens = @state.context_tokens
        if tokens > context_limit
          return Phase::COMPACT unless @state.compacted_at_turn == @state.turn

          overflow!(tokens)
        elsif tokens > context_budget && compact_gap_elapsed?
          Phase::COMPACT
        else
          Phase::LLM
        end
      end

      # The provider rejected the model call as too long: the estimate goes past the hard
      # limit, so the next turn boundary compacts regardless of the gap and the call is
      # retried once. If this request was already compacted, compacting again cannot help.
      sig { params(message: String).void }
      def context_rejected!(message)
        if @state.compacted_at_turn == @state.turn
          return @state.finish!(status: Contracts::RunStatus::FAILED,
                                summary: "model call failed: #{message} (still too long after compacting)")
        end

        @state.context_tokens = [@state.context_tokens, context_limit + 1].max
        @state.phase = Phase::TURN
      end

      private

      # More than `compact_keep_turns` turns to fold before the first compaction, and at
      # least `compact_min_turn_gap` turns since the last attempt.
      sig { returns(T::Boolean) }
      def compact_gap_elapsed?
        last = @state.compacted_at_turn
        since = last.nil? ? @state.turn : @state.turn - last
        since >= (last.nil? ? @options.compact_keep_turns + 1 : @options.compact_min_turn_gap)
      end

      sig { params(tokens: Integer).returns(String) }
      def overflow!(tokens)
        @state.finish!(status: Contracts::RunStatus::FAILED,
                       summary: "context window exceeded: the next request needs about #{tokens} tokens but " \
                                "#{current_model.primary} allows #{context_limit} (window #{context_window} minus " \
                                "the output reserve), and compaction at turn #{@state.turn} did not bring it under")
        Phase::FINISH
      end

      sig { returns(T.nilable(String)) }
      def exhausted_reason
        budget = @input.plan.budget
        return "max_usd" if @state.total_spend_usd_micros >= cap_usd_micros
        return "max_turns" if @state.turn >= budget.max_turns
        return "max_tool_calls" if @state.tool_calls >= budget.max_tool_calls

        nil
      end

      sig { params(reason: String).void }
      def handle_exhaustion!(reason)
        @state.exhausted = reason
        case @input.plan.budget.on_exhausted
        when "stop" then stop!(reason)
        when "downgrade_model" then downgrade!(reason)
        else @state.final_turn = "budget"
        end
      end

      sig { params(reason: String).void }
      def stop!(reason)
        @state.finish!(status: Contracts::RunStatus::BUDGET_EXHAUSTED, summary: "budget exhausted (#{reason})")
      end

      # Switch to the cheap alias once and continue to a secondary cap of max_usd plus
      # `downgrade_extra_percent` (integer micro-USD, rounded down); anything else stops.
      sig { params(reason: String).void }
      def downgrade!(reason)
        cheap = @options.cheap_alias
        return stop!(reason) unless reason == "max_usd" && cheap && @state.secondary_cap_usd_micros.nil?

        @state.model = Contracts::ModelSpec.new(primary: cheap, params: @input.plan.model.params)
        max = @input.plan.budget.max_usd_micros
        @state.secondary_cap_usd_micros = max + (max * @options.downgrade_extra_percent / 100)
        @state.exhausted = nil
      end

      sig { returns(String) }
      def final_status
        @state.final_turn == "cancel" ? Contracts::RunStatus::CANCELED : Contracts::RunStatus::BUDGET_EXHAUSTED
      end
    end
  end
end

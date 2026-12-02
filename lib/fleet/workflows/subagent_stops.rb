# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/workflows/commands"
require "fleet/workflows/state"
require "fleet/workflows/subagent_payloads"

module Fleet
  module Workflows
    # Waiting for children and stopping them (design §12). A wait returns once its children
    # ended; each ended child is then collected (its spend read from the registry). A
    # stopping run escalates per child: the `cancel` signal (graceful: one summarizing
    # turn), after the grace Temporal cancellation, after another grace the child is
    # abandoned (its workflow is terminated when the parent closes, its sandbox left to
    # the reaper). A run stops its children when it is canceled, when its deadline passed
    # while it waits, and when it finishes. Pure over State.
    class SubagentStops
      extend T::Sig

      Handle = Payloads::SubagentHandle

      sig { returns(Float) }
      attr_reader :grace

      sig { params(state: State, clock: T.proc.returns(Float), grace: Float, remaining: T.proc.returns(Float)).void }
      def initialize(state, clock, grace, remaining)
        @state = state
        @clock = clock
        @grace = grace
        @remaining = remaining
      end

      # A canceled run passes the cancel on to every running child at once, whatever it is
      # doing itself.
      sig { returns(T.nilable(Commands::CancelSubagents)) }
      def cancel_command
        return nil unless @state.cancel_requested

        fresh = running(@state.subagents).select { |h| h.stop.empty? }
        fresh.empty? ? nil : stop!(fresh, Handle::GRACEFUL)
      end

      # FINISH: the run does not close over live children (parent close policy TERMINATE
      # would kill them mid-cleanup): they are stopped and settled first, and the outcome's
      # spend then includes them. Nil once nothing is left.
      sig { returns(T.nilable(Commands::Any)) }
      def drain_command
        command = settle(@state.live_subagents, stopping: true)
        return command if command

        outcome = @state.outcome
        total = @state.total_spend_usd_micros
        if outcome && outcome.spend_usd_micros != total
          @state.outcome = Contracts::RunOutcome.from_hash(outcome.to_h.merge("spend_usd_micros" => total))
        end
        nil
      end

      # True once a wait for `targets` should return: none runs any more, or a cancel
      # arrived that has not been passed on.
      sig { params(targets: T::Array[Handle]).returns(T::Boolean) }
      def wake?(targets)
        return true if running(targets).empty?

        @state.cancel_requested && running(@state.subagents).any? { |h| h.stop.empty? }
      end

      sig { returns(T::Boolean) }
      def stopping? = @state.cancel_requested || @remaining.call <= 0.0

      # Waits for running targets (escalating their stop when stopping), then collects the
      # ended ones; nil when every target is collected.
      sig { params(targets: T::Array[Handle], stopping: T::Boolean).returns(T.nilable(Commands::Any)) }
      def settle(targets, stopping:)
        if stopping
          command = escalate(targets)
          return command if command
        end
        live = running(targets)
        unless live.empty?
          return Commands::Wait.new(reason: "subagent", timeout_seconds: stopping ? grace_left(live) : @remaining.call)
        end

        ended = targets.find { |h| h.status == Handle::FINISHED }
        ended && Commands::CollectSubagent.new(input: Payloads::SubagentCollectInput.new(run_id: ended.run_id))
      end

      private

      sig { params(targets: T::Array[Handle]).returns(T.nilable(Commands::CancelSubagents)) }
      def escalate(targets)
        live = running(targets)
        fresh = live.select { |h| h.stop.empty? }
        return stop!(fresh, Handle::GRACEFUL) unless fresh.empty?

        now = @clock.call
        overdue = live.select { |h| now - h.stop_at >= @grace }
        graceful = overdue.select { |h| h.stop == Handle::GRACEFUL }
        return stop!(graceful, Handle::HARD) unless graceful.empty?

        overdue.each { |h| abandon!(h) }
        nil
      end

      sig { params(handles: T::Array[Handle], level: String).returns(Commands::CancelSubagents) }
      def stop!(handles, level)
        now = @clock.call
        handles.each do |h|
          h.stop = level
          h.stop_at = now
        end
        Commands::CancelSubagents.new(run_ids: handles.map(&:run_id), hard: level == Handle::HARD)
      end

      sig { params(handle: Handle).void }
      def abandon!(handle)
        handle.stop = Handle::ABANDONED
        handle.status = Handle::FINISHED
        handle.error = "did not stop within #{@grace.to_i}s of its cancellation; left to the reaper"
      end

      sig { params(live: T::Array[Handle]).returns(Float) }
      def grace_left(live) = [@grace - (@clock.call - live.map(&:stop_at).min.to_f), 0.0].max

      sig { params(handles: T::Array[Handle]).returns(T::Array[Handle]) }
      def running(handles) = handles.select { |h| h.status == Handle::RUNNING }
    end
  end
end

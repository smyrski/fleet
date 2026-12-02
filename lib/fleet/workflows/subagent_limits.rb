# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/money"
require "fleet/workflows/state"
require "fleet/workflows/subagent_payloads"

module Fleet
  module Workflows
    # The rules a `spawn_subagent` call must pass before anything starts (design §12):
    # subagents enabled, depth under max_depth (root is 0), a child from the allowed list, a
    # task, max_concurrent and max_total, and a budget carved from what the parent has left.
    # Pure over State; every refusal is the text the model reads.
    class SubagentLimits
      extend T::Sig

      Handle = Payloads::SubagentHandle
      PPM = 1_000_000

      sig { params(input: Contracts::RunInput, state: State, clock: T.proc.returns(Float)).void }
      def initialize(input, state, clock)
        @input = input
        @state = state
        @clock = clock
      end

      sig { params(args: T::Hash[String, T.untyped]).returns(T.nilable(String)) }
      def refusal(args)
        spec = @input.plan.subagents
        return "subagents are not enabled for this agent" unless spec.enabled

        depth = @input.lineage.depth
        if depth >= spec.max_depth
          return "this run is a subagent at depth #{depth} and max_depth is #{spec.max_depth}; it cannot spawn"
        end

        argument_refusal(args) || limit_refusal(spec)
      end

      # min(remaining x budget_share, budget_usd), integer micro-USD, where remaining is
      # what the run has neither spent nor reserved for other children; an error text when
      # nothing can be given.
      sig { params(requested: T.untyped).returns(T.any(Integer, String)) }
      def carve(requested)
        remaining = remaining_usd_micros
        cap = remaining * @input.plan.subagents.budget_share_ppm / PPM
        unless requested.nil?
          return "budget_usd must be a non-negative dollar amount" if Money.usd_error(requested)

          cap = [cap, Money.parse_usd(requested)].min
        end
        return cap if cap.positive?

        "no budget is left for a subagent: #{Money.format_usd(remaining, places: 6)} remains unreserved"
      end

      # An allowed-list entry or the model's `agent`: `name` is an agent of the parent's
      # team, `team/name` any team's.
      sig { params(name: String).returns(Contracts::AgentRef) }
      def agent_ref(name)
        team, agent = name.include?("/") ? name.split("/", 2) : [@input.plan.agent.team, name]
        Contracts::AgentRef.new(team: team.to_s, name: agent.to_s)
      end

      sig { returns(Float) }
      def remaining_seconds = [@state.deadline_at - @clock.call, 0.0].max

      private

      sig { params(args: T::Hash[String, T.untyped]).returns(T.nilable(String)) }
      def argument_refusal(args)
        name = args["agent"].to_s
        allowed = @input.plan.subagents.allowed
        unless allowed.map { |a| agent_ref(a).to_s }.include?(agent_ref(name).to_s)
          return "agent #{name.inspect} is not an allowed subagent (allowed: #{allowed.join(', ')})"
        end
        return "spawn_subagent needs a task" if args["task"].to_s.strip.empty?
        return "context must be an object" unless args["context"].nil? || args["context"].is_a?(Hash)

        [nil, true, false].include?(args["wait"]) ? nil : "wait must be true or false"
      end

      sig { params(spec: Contracts::SubagentSpec).returns(T.nilable(String)) }
      def limit_refusal(spec)
        running = @state.subagents.count { |h| h.status == Handle::RUNNING }
        if running >= spec.max_concurrent
          return "#{running} subagents are running and max_concurrent is #{spec.max_concurrent}; await one first"
        end
        if @state.subagents_spawned >= spec.max_total
          return "#{@state.subagents_spawned} subagents were started and max_total is #{spec.max_total}"
        end

        remaining_seconds < 1.0 ? "no wallclock time is left for a subagent" : nil
      end

      sig { returns(Integer) }
      def remaining_usd_micros
        cap = @state.secondary_cap_usd_micros || @input.plan.budget.max_usd_micros
        [cap - @state.total_spend_usd_micros - @state.subagent_reserved_usd_micros, 0].max
      end
    end
  end
end

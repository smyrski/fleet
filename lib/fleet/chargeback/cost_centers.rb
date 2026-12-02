# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Chargeback
    # Where each team's spend is booked in the finance system (design §13 "Chargeback"),
    # from the platform values file's `teams:` block, next to the team caps:
    #
    #   teams:
    #     payments:
    #       daily_usd: 200
    #       cost_center: CC-4100
    #       agents:
    #         fraud-review: { cost_center: CC-4180 }   # this agent's runs book elsewhere
    #
    # A line is booked to its root agent's override, else its team's cost center. Spend of
    # a team with neither is unmapped: it is still billed to the team, under no cost center,
    # and every statement and report shows it as unmapped rather than dropping it.
    class CostCenters < T::Struct
      extend T::Sig

      CODE = %r{\A[A-Za-z0-9][A-Za-z0-9 ._:/-]{0,63}\z}
      AGENT_KEYS = %w[cost_center].freeze

      const :teams, T::Hash[String, String], default: {}
      # "team/agent" => cost center
      const :agents, T::Hash[String, String], default: {}

      # The cost center for spend of `agent`'s runs (a root agent of `team`), or nil.
      sig { params(team: String, agent: String).returns(T.nilable(String)) }
      def for(team, agent)
        agents.fetch("#{team}/#{agent}") { teams[team] }
      end

      # Parses `cost_center` and `agents` out of every `teams:` entry. The entries' other keys
      # are the team caps (Gateway::TeamCaps) and are not read here. A malformed value raises
      # ArgumentError naming `source` and the key path.
      sig { params(values: T::Hash[String, T.untyped], source: String).returns(CostCenters) }
      def self.parse(values, source:)
        teams = values["teams"] || {}
        return new unless teams.is_a?(Hash) # TeamCaps.parse reports this one

        team_codes = T.let({}, T::Hash[String, String])
        agent_codes = T.let({}, T::Hash[String, String])
        teams.each do |team, entry|
          next unless entry.is_a?(Hash)

          path = "#{source}: teams.#{team}"
          code = code(entry["cost_center"], "#{path}.cost_center")
          team_codes[team.to_s] = code if code
          agents(entry["agents"], "#{path}.agents").each { |name, value| agent_codes["#{team}/#{name}"] = value }
        end
        new(teams: team_codes, agents: agent_codes)
      end

      sig { params(entry: T.untyped, path: String).returns(T::Hash[String, String]) }
      def self.agents(entry, path)
        return {} if entry.nil?
        raise ArgumentError, "#{path} must be a mapping of agent name to {cost_center}" unless entry.is_a?(Hash)

        entry.each_with_object({}) do |(name, override), out|
          unless override.is_a?(Hash) && (override.keys - AGENT_KEYS).empty?
            raise ArgumentError, "#{path}.#{name} must be a mapping with only cost_center"
          end

          code = code(override["cost_center"], "#{path}.#{name}.cost_center")
          out[name.to_s] = code if code
        end
      end

      # A cost center code: a string (or an integer, as YAML reads `4100`) of letters,
      # digits, space and `._:/-`, at most 64 characters. nil when absent.
      sig { params(value: T.untyped, path: String).returns(T.nilable(String)) }
      def self.code(value, path)
        return nil if value.nil?

        text = value.is_a?(Integer) ? value.to_s : value
        unless text.is_a?(String) && CODE.match?(text)
          raise ArgumentError, "#{path} must be a cost center code (letters, digits, space, ._:/-; at most 64)"
        end

        text
      end
    end
  end
end

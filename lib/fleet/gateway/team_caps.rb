# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/money"

module Fleet
  module Gateway
    # One team's platform-owned spend caps (design §13), in integer micro-USD: what every
    # agent of the team may use together (settled spend plus open reservations) in a UTC
    # day and month. nil: no cap for that window. `critical_bypass` lets `critical`
    # triggers start past the caps, as they do past the platform daily cap.
    class TeamCap < T::Struct
      const :daily_usd_micros, T.nilable(Integer), default: nil
      const :monthly_usd_micros, T.nilable(Integer), default: nil
      const :critical_bypass, T::Boolean, default: true
    end

    # The `teams:` and `teams_default:` blocks of the platform values file
    # (deploy/platform/values.yaml):
    #
    #   teams:
    #     payments: { daily_usd: 200, monthly_usd: 4000 }
    #     search: { daily_usd: 50, critical_bypass: false }
    #     sandbox-team: {}          # explicitly uncapped, even with a teams_default
    #     billing: { cost_center: CC-4100 }   # chargeback only: still capped by the default
    #   teams_default: { daily_usd: 100 }
    #
    # A team's entry replaces the default as a whole; a team with neither has no team cap.
    # An entry's `cost_center` and `agents` keys are its chargeback mapping
    # (Chargeback::CostCenters), and an entry with nothing else does not count as caps.
    class TeamCaps < T::Struct
      extend T::Sig

      KEYS = %w[daily_usd monthly_usd critical_bypass].freeze
      # A team entry's chargeback mapping (Chargeback::CostCenters), not caps; teams_default
      # carries caps only.
      CHARGEBACK_KEYS = %w[cost_center agents].freeze
      TEAM = /\A[a-z0-9]([a-z0-9-]*[a-z0-9])?\z/

      const :teams, T::Hash[String, TeamCap], default: {}
      const :default, T.nilable(TeamCap), default: nil

      # The caps that apply to `team`, or nil when it has none.
      sig { params(team: String).returns(T.nilable(TeamCap)) }
      def for(team)
        teams.fetch(team) { default }
      end

      # Parses the values file's `teams` and `teams_default` entries. Any malformed value
      # raises ArgumentError naming `source` (the file) and the key path, so a bad cap stops
      # the gateway at boot instead of admitting runs uncapped.
      sig { params(values: T::Hash[String, T.untyped], source: String).returns(TeamCaps) }
      def self.parse(values, source:)
        teams = values["teams"] || {}
        raise ArgumentError, "#{source}: teams must be a mapping of team name to caps" unless teams.is_a?(Hash)

        parsed = teams.to_h do |team, entry|
          unless team.is_a?(String) && TEAM.match?(team)
            raise ArgumentError, "#{source}: teams: #{team.inspect} is not a team name (lowercase letters, digits, -)"
          end

          [team, cap(entry, "#{source}: teams.#{team}", chargeback: true)]
        end
        parsed.reject! { |team, _| chargeback_only?(teams[team]) }
        default = values["teams_default"]
        new(teams: parsed, default: default.nil? ? nil : cap(default, "#{source}: teams_default"))
      end

      # An entry that only maps the team to a cost center: the team keeps the default caps.
      sig { params(entry: T.untyped).returns(T::Boolean) }
      def self.chargeback_only?(entry)
        return false unless entry.is_a?(Hash) && !entry.empty?

        (entry.keys - CHARGEBACK_KEYS).empty?
      end

      sig { params(entry: T.untyped, path: String, chargeback: T::Boolean).returns(TeamCap) }
      def self.cap(entry, path, chargeback: false)
        entry ||= {}
        raise ArgumentError, "#{path} must be a mapping (#{KEYS.join(', ')})" unless entry.is_a?(Hash)

        keys = chargeback ? KEYS + CHARGEBACK_KEYS : KEYS
        unknown = entry.keys - keys
        if unknown.any?
          allowed = keys.join(", ")
          raise ArgumentError, "#{path}: unknown key #{unknown.first.inspect} (allowed: #{allowed})"
        end

        bypass = entry.fetch("critical_bypass", true)
        raise ArgumentError, "#{path}.critical_bypass must be true or false" unless [true, false].include?(bypass)

        TeamCap.new(daily_usd_micros: usd(entry, "daily_usd", path),
                    monthly_usd_micros: usd(entry, "monthly_usd", path), critical_bypass: bypass)
      end

      sig { params(entry: T::Hash[T.untyped, T.untyped], key: String, path: String).returns(T.nilable(Integer)) }
      def self.usd(entry, key, path)
        value = entry[key]
        return nil if value.nil?

        error = Money.usd_error(value)
        raise ArgumentError, "#{path}.#{key}: #{error}" if error

        Money.parse_usd(value)
      end
    end
  end
end

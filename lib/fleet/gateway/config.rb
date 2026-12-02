# typed: strict
# frozen_string_literal: true

require "active_support"
require "active_support/core_ext/enumerable"
require "json"
require "sorbet-runtime"
require "yaml"
require "fleet/gateway/team_caps"
require "fleet/chargeback/cost_centers"
require "fleet/money"

module Fleet
  module Gateway
    # Gateway settings, read from the environment by `from_env`, plus the platform-owned
    # team caps from the platform values file (FLEET_PLATFORM_VALUES, default
    # deploy/platform/values.yaml, the file the control worker reads). Secrets live here and
    # nowhere else; `inspect` redacts them so a logged config never leaks a token.
    class Config < T::Struct
      extend T::Sig

      DEFAULT_VALUES_PATH = T.let(File.expand_path("../../../deploy/platform/values.yaml", __dir__), String)

      const :port, Integer, default: 8080
      const :database_url, T.nilable(String), default: nil # nil => in-memory registry
      const :temporal_address, String, default: "localhost:7233"
      const :temporal_namespace, String, default: "default"
      const :task_queue, String, default: "brain"
      const :webhook_secrets, T::Hash[String, String], default: {} # source => shared secret
      const :bundle_root, String, default: "bundles"
      const :rate_limit_per_minute, Integer, default: 60
      const :max_parallel, Integer, default: 10
      # FLEET_PLATFORM_DAILY_USD in micro-USD; nil => no platform cap (design §13).
      const :platform_daily_usd_micros, T.nilable(Integer), default: nil
      # How long a trigger event id stays claimed by the run it started, so a re-sent event
      # starts nothing (design §8.8a). Hours; seven days by default.
      const :trigger_dedupe_hours, Integer, default: 168
      # Per-team daily and monthly caps across a team's agents (values file `teams:`,
      # `teams_default:`; design §13). Empty: no team is capped.
      const :team_caps, TeamCaps, default: TeamCaps.new
      # Team and agent cost centers for chargeback (values file `teams.<team>.cost_center`
      # and `.agents`; design §13 "Chargeback"). Empty: all spend is unmapped.
      const :cost_centers, Chargeback::CostCenters, default: Chargeback::CostCenters.new

      # `values_path` defaults to FLEET_PLATFORM_VALUES, else deploy/platform/values.yaml; a
      # missing file means no team caps and no cost centers.
      sig { params(env: T::Hash[String, T.nilable(String)], values_path: T.nilable(String)).returns(Config) }
      def self.from_env(env, values_path: nil)
        path = values_path || present(env["FLEET_PLATFORM_VALUES"]) || DEFAULT_VALUES_PATH
        values = platform_values(path)
        new(
          port: integer(env, "PORT", 8080),
          database_url: present(env["DATABASE_URL"]),
          temporal_address: present(env["TEMPORAL_ADDRESS"]) || "localhost:7233",
          temporal_namespace: present(env["TEMPORAL_NAMESPACE"]) || "default",
          task_queue: present(env["FLEET_TASK_QUEUE"]) || "brain",
          webhook_secrets: secrets(env["FLEET_WEBHOOK_SECRETS"]),
          bundle_root: present(env["FLEET_BUNDLE_ROOT"]) || "bundles",
          rate_limit_per_minute: integer(env, "FLEET_RATE_LIMIT_PER_MINUTE", 60),
          max_parallel: integer(env, "FLEET_MAX_PARALLEL", 10),
          platform_daily_usd_micros: usd_micros(env, "FLEET_PLATFORM_DAILY_USD"),
          trigger_dedupe_hours: integer(env, "FLEET_TRIGGER_DEDUPE_HOURS", 168),
          team_caps: TeamCaps.parse(values, source: path),
          cost_centers: Chargeback::CostCenters.parse(values, source: path)
        )
      end

      # The values file at `path`; empty when the file does not exist.
      sig { params(path: String).returns(T::Hash[String, T.untyped]) }
      def self.platform_values(path)
        return {} unless File.file?(path)

        values = begin
          YAML.safe_load_file(path) || {}
        rescue Psych::Exception => e
          raise ArgumentError, "#{path}: not valid YAML (#{e.message})"
        end
        raise ArgumentError, "#{path}: must be a YAML mapping" unless values.is_a?(Hash)

        values
      end

      sig { params(value: T.nilable(String)).returns(T.nilable(String)) }
      def self.present(value)
        value.nil? || value.strip.empty? ? nil : value.strip
      end

      sig { params(env: T::Hash[String, T.nilable(String)], key: String, default: Integer).returns(Integer) }
      def self.integer(env, key, default)
        value = present(env[key])
        return default if value.nil?
        raise ArgumentError, "#{key} must be a positive integer" unless value.match?(/\A\d+\z/) && value.to_i.positive?

        value.to_i
      end

      # A non-negative decimal USD amount as exact integer micro-USD, or nil when unset. At
      # most six decimal places; the text is parsed exactly, never through a Float.
      sig { params(env: T::Hash[String, T.nilable(String)], key: String).returns(T.nilable(Integer)) }
      def self.usd_micros(env, key)
        value = present(env[key])
        return nil if value.nil?
        unless value.match?(/\A\d+(\.\d+)?\z/)
          raise ArgumentError, "#{key} must be a non-negative decimal number of USD"
        end

        Money.parse_usd(value)
      rescue Money::InvalidAmount => e
        raise ArgumentError, "#{key}: #{e.message}"
      end

      # FLEET_WEBHOOK_SECRETS is a JSON object {source => secret}. The raw value is never
      # echoed in an error message.
      sig { params(raw: T.nilable(String)).returns(T::Hash[String, String]) }
      def self.secrets(raw)
        value = present(raw)
        return {} if value.nil?

        parsed = begin
          JSON.parse(value)
        rescue JSON::ParserError
          raise ArgumentError, "FLEET_WEBHOOK_SECRETS must be a JSON object"
        end
        raise ArgumentError, "FLEET_WEBHOOK_SECRETS must be a JSON object of strings" unless strings?(parsed)

        parsed
      end

      sig { params(parsed: T.untyped).returns(T::Boolean) }
      def self.strings?(parsed)
        return false unless parsed.is_a?(Hash)

        parsed.all? { |k, v| k.is_a?(String) && v.is_a?(String) }
      end

      sig { returns(String) }
      def inspect
        redacted = webhook_secrets.keys.index_with("[REDACTED]")
        "#<#{self.class.name} #{to_h.merge('webhook_secrets' => redacted)}>"
      end

      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        T.unsafe(self).serialize
      end
    end
  end
end

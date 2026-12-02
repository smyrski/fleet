# typed: strict
# frozen_string_literal: true

require "uri"
require "sorbet-runtime"
require "fleet/schema/units"

module Fleet
  module Schema
    # A `database` trigger from agent.yaml, typed (design §7.4). The validator checks the
    # same limits the poller relies on: a Postgres target without credentials in it, an
    # interval no shorter than the platform floor, and a mode the poller knows.
    class DatabaseTrigger < T::Struct
      extend T::Sig

      DRIVERS = T.let({ "postgres" => "postgres", "postgresql" => "postgres" }.freeze, T::Hash[String, String])
      MIN_INTERVAL_SECONDS = 60
      # Placeholder the query binds the cursor to. `::cursor` (a cast) is not a placeholder.
      CURSOR_PLACEHOLDER = /(?<!:):cursor\b/
      INITIAL_NOW = "now"

      const :credential, String
      const :target, String # postgres://host:port/dbname, no userinfo
      const :query, String
      const :cursor_column, String
      const :cursor_initial, String, default: INITIAL_NOW
      const :interval_seconds, Integer
      const :mode, String, default: "per_row"
      const :dedupe_key, T.nilable(String), default: nil
      const :cooldown_seconds, Integer

      # Parses the verbatim trigger hash (as stored on the agent version). Raises
      # ArgumentError on a field the schema should already have rejected.
      sig { params(config: T::Hash[String, T.untyped]).returns(DatabaseTrigger) }
      def self.parse(config)
        cursor = config.fetch("cursor")
        interval = Units.duration_seconds(config.fetch("interval"))
        new(credential: config.fetch("credential"), target: config.fetch("target"), query: config.fetch("query"),
            cursor_column: cursor.fetch("column"), cursor_initial: cursor.fetch("initial", INITIAL_NOW).to_s,
            interval_seconds: interval, mode: config.fetch("mode", "per_row"), dedupe_key: config["dedupe_key"],
            cooldown_seconds: config.key?("cooldown") ? Units.duration_seconds(config.fetch("cooldown")) : interval)
      end

      # Problems with `target`, or an empty list. Credentials come from Vault, so a target
      # carrying a user or password is refused rather than silently used.
      sig { params(target: String).returns(T::Array[String]) }
      def self.target_errors(target)
        uri = URI.parse(target)
        return ["target scheme must be one of #{DRIVERS.keys.join(', ')}"] unless DRIVERS.key?(uri.scheme.to_s)

        errors = []
        errors << "target must not carry credentials; they come from Vault" unless uri.userinfo.nil?
        errors << "target needs a host" if uri.host.to_s.empty?
        errors << "target needs a database name" if uri.path.to_s.delete_prefix("/").empty?
        errors
      rescue URI::InvalidURIError
        ["target is not a valid URL"]
      end

      sig { returns(String) }
      def driver
        DRIVERS.fetch(URI.parse(target).scheme.to_s)
      end
    end
  end
end

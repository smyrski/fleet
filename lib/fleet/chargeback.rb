# typed: strict
# frozen_string_literal: true

require "logger"
require "uri"
require "sorbet-runtime"
require "fleet/siem"
require "fleet/chargeback/period"
require "fleet/chargeback/cost_centers"
require "fleet/chargeback/statement"
require "fleet/chargeback/report"
require "fleet/chargeback/closed_period"
require "fleet/chargeback/feed"
require "fleet/chargeback/http_sink"
require "fleet/chargeback/exporter"

module Fleet
  # Chargeback (design §13 "Chargeback"): statements of what each team's agents spent, from
  # the cost ledger, per month and per date range; closing a month; and pushing closed
  # statements to a finance system. The push exporter runs in the control worker, like
  # SIEM export, configured from the environment:
  #
  #   FLEET_CHARGEBACK_URL          the finance endpoint; unset turns the push off
  #   FLEET_CHARGEBACK_TOKEN        bearer token for it (optional)
  #   FLEET_CHARGEBACK_NAME         cursor name, one per destination (default "default")
  #   FLEET_CHARGEBACK_FORMAT       json (default) or csv
  #   FLEET_CHARGEBACK_INTERVAL_MS  pause between passes that found nothing (default 30000)
  #   FLEET_CHARGEBACK_BATCH        statements per pass (default 10)
  module Chargeback
    extend T::Sig

    class Config < T::Struct
      const :url, String
      const :token, T.nilable(String), default: nil
      const :name, String, default: "default"
      const :format, String, default: "json"
      const :interval_ms, Integer, default: 30_000
      const :max_backoff_ms, Integer, default: 300_000
      const :batch_size, Integer, default: 10
    end

    Env = T.type_alias { T::Hash[String, T.nilable(String)] }

    # The push configuration, or nil when FLEET_CHARGEBACK_URL is unset. Raises
    # ArgumentError for an unknown format or a malformed number, at boot.
    sig { params(env: Env).returns(T.nilable(Config)) }
    def self.config_from_env(env)
      url = env["FLEET_CHARGEBACK_URL"].to_s.strip
      return nil if url.empty?

      format = (env["FLEET_CHARGEBACK_FORMAT"] || "json").strip
      unless Report::FORMATS.include?(format)
        raise ArgumentError, "FLEET_CHARGEBACK_FORMAT must be json or csv, not #{format.inspect}"
      end

      Config.new(url: url, token: env["FLEET_CHARGEBACK_TOKEN"], name: env["FLEET_CHARGEBACK_NAME"] || "default",
                 format: format, interval_ms: Integer(env["FLEET_CHARGEBACK_INTERVAL_MS"] || 30_000),
                 batch_size: Integer(env["FLEET_CHARGEBACK_BATCH"] || 10))
    end

    # The push exporter for this environment, started; nil when it is off.
    sig { params(env: Env, feed: T.nilable(Feed), logger: Logger).returns(T.nilable(Siem::Runner)) }
    def self.start(env:, feed:, logger:)
      config = config_from_env(env)
      return nil if config.nil?

      unless feed
        logger.warn("FLEET_CHARGEBACK_URL is set but the registry is not Postgres: chargeback push is off")
        return nil
      end

      sink = HttpSink.new(url: config.url, token: config.token, format: config.format)
      exporter = Exporter.new(feed: feed, sink: sink, name: config.name, batch_size: config.batch_size)
      logger.info("chargeback push #{config.name} to #{URI(config.url).host} as #{config.format}")
      Siem::Runner.new(exporter, interval_ms: config.interval_ms, max_backoff_ms: config.max_backoff_ms,
                                 logger: logger, label: "chargeback push").start
    end
  end
end

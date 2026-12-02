# typed: strict
# frozen_string_literal: true

require "logger"
require "sorbet-runtime"
require "fleet/siem/job"
require "fleet/siem/feed"
require "fleet/siem/filter"
require "fleet/siem/http_sink"
require "fleet/siem/exporter"

module Fleet
  # SIEM export of the audit trail (design §16, §17): security-relevant audit events
  # (approvals and their decisions, policy and OpenAPPA decisions, credential issuance and
  # revocation by name, quota refusals, operator actions) streamed from Postgres to an HTTP
  # collector as NDJSON, at least once, by the control worker. Configured from the
  # environment:
  #
  #   FLEET_SIEM_URL          the collector endpoint; unset turns export off
  #   FLEET_SIEM_TOKEN        bearer token for it (optional)
  #   FLEET_SIEM_NAME         cursor name, one per destination (default "default")
  #   FLEET_SIEM_CATEGORIES   comma list (default approval,policy,credential,quota,admin,reaper,
  #                           chargeback; also run)
  #   FLEET_SIEM_KINDS        extra audit kinds to send, `prefix*` allowed
  #   FLEET_SIEM_REDACT       detail paths to replace (default arguments,call.arguments,decision.reason;
  #                           "" for none)
  #   FLEET_SIEM_HASH         detail paths to hash (default accessor; "" for none)
  #   FLEET_SIEM_INTERVAL_MS  pause between passes that found nothing (default 2000)
  #   FLEET_SIEM_BATCH        records per pass (default 200)
  #   FLEET_SIEM_GAP_GRACE_MS how long an id gap may stay open before it is skipped (default 10000)
  #   FLEET_SIEM_START        where a destination's cursor starts the first time: `latest` (the
  #                           default: only events after the first deploy) or `earliest` (the
  #                           whole audit trail). Ignored once the cursor exists.
  module Siem
    extend T::Sig

    class Config < T::Struct
      const :url, String
      const :token, T.nilable(String), default: nil
      const :name, String, default: "default"
      const :filter, Filter, factory: -> { Filter.new }
      const :interval_ms, Integer, default: 2_000
      const :max_backoff_ms, Integer, default: 60_000
      const :batch_size, Integer, default: 200
      const :gap_grace_ms, Integer, default: 10_000
      const :from_latest, T::Boolean, default: true
    end

    Env = T.type_alias { T::Hash[String, T.nilable(String)] }

    # The configuration, or nil when FLEET_SIEM_URL is unset. Raises Filter::ConfigError
    # (an unknown category) or ArgumentError (a malformed number) at boot.
    sig { params(env: Env).returns(T.nilable(Config)) }
    def self.config_from_env(env)
      url = env["FLEET_SIEM_URL"].to_s.strip
      return nil if url.empty?

      filter = Filter.new(categories: list(env, "FLEET_SIEM_CATEGORIES", Filter::DEFAULT_CATEGORIES),
                          kinds: list(env, "FLEET_SIEM_KINDS", []),
                          redact: list(env, "FLEET_SIEM_REDACT", Filter::DEFAULT_REDACT),
                          hash: list(env, "FLEET_SIEM_HASH", Filter::DEFAULT_HASH))
      Config.new(url: url, token: env["FLEET_SIEM_TOKEN"], name: env["FLEET_SIEM_NAME"] || "default", filter: filter,
                 interval_ms: Integer(env["FLEET_SIEM_INTERVAL_MS"] || 2_000),
                 batch_size: Integer(env["FLEET_SIEM_BATCH"] || 200),
                 gap_grace_ms: Integer(env["FLEET_SIEM_GAP_GRACE_MS"] || 10_000), from_latest: from_latest?(env))
    end

    STARTS = %w[latest earliest].freeze

    # FLEET_SIEM_START: true for `latest` (the default), false for `earliest`.
    sig { params(env: Env).returns(T::Boolean) }
    def self.from_latest?(env)
      value = (env["FLEET_SIEM_START"] || "latest").strip
      unless STARTS.include?(value)
        raise ArgumentError,
              "FLEET_SIEM_START must be latest or earliest, not #{value.inspect}"
      end

      value == "latest"
    end

    # A comma list; unset means the default, set but empty means none.
    sig { params(env: Env, name: String, default: T::Array[String]).returns(T::Array[String]) }
    def self.list(env, name, default)
      value = env[name]
      return default if value.nil?

      value.split(",").map(&:strip).reject(&:empty?)
    end

    # Runs an exporter (SIEM export, or the chargeback push, Chargeback::Exporter) on a
    # thread until `stop`: a pass right after one that delivered, an `interval_ms` pause
    # after one that found nothing (or found the claim held), and a doubling backoff up to
    # `max_backoff_ms` after a failure. `label` names the exporter in the log.
    class Runner
      extend T::Sig

      sig do
        params(exporter: Job, interval_ms: Integer, max_backoff_ms: Integer, logger: Logger, label: String).void
      end
      def initialize(exporter, interval_ms:, max_backoff_ms:, logger:, label: "SIEM export")
        @exporter = exporter
        @interval_ms = interval_ms
        @max_backoff_ms = max_backoff_ms
        @logger = logger
        @label = label
        @stop = T.let(Queue.new, Queue)
        @thread = T.let(nil, T.nilable(Thread))
      end

      sig { returns(Runner) }
      def start
        @thread ||= Thread.new { run }
        self
      end

      sig { void }
      def stop
        @stop << :stop
        @thread&.join
        @thread = nil
      end

      # One pass and the pause before the next, in milliseconds.
      sig { params(failures: Integer).returns([Integer, Integer]) }
      def pass(failures)
        delivered = @exporter.tick
        [0, delivered.to_i.positive? ? 0 : @interval_ms]
      rescue StandardError => e
        failures += 1
        @logger.warn("#{@label} #{@exporter.name} failed (attempt #{failures}): #{e.class}: #{e.message}")
        [failures, [@interval_ms << [failures - 1, 16].min, @max_backoff_ms].min]
      end

      private

      sig { void }
      def run
        failures = 0
        loop do
          failures, pause_ms = pass(failures)
          break if pause_ms.positive? ? @stop.pop(timeout: Rational(pause_ms, 1000)) : !@stop.empty?
        end
      end
    end

    # The runner for this environment, started; nil when export is off.
    sig do
      params(env: Env, feed: T.nilable(Feed), logger: Logger).returns(T.nilable(Runner))
    end
    def self.start(env:, feed:, logger:)
      config = config_from_env(env)
      return nil if config.nil?

      unless feed
        logger.warn("FLEET_SIEM_URL is set but the registry is not Postgres: SIEM export is off")
        return nil
      end

      exporter = Exporter.new(feed: feed, sink: HttpSink.new(url: config.url, token: config.token),
                              filter: config.filter, name: config.name, batch_size: config.batch_size,
                              gap_grace_ms: config.gap_grace_ms, from_latest: config.from_latest)
      logger.info("SIEM export #{config.name} to #{URI(config.url).host}")
      Runner.new(exporter, interval_ms: config.interval_ms, max_backoff_ms: config.max_backoff_ms,
                           logger: logger).start
    end
  end
end

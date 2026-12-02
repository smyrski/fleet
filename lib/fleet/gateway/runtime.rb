# typed: strict
# frozen_string_literal: true

require "logger"
require "temporalio/client"
require "fleet/registry"
require "fleet/telemetry"
require "fleet/control/notifier"
require "fleet/control/slack/client"
require "fleet/gateway/auth"
require "fleet/gateway/authority"
require "fleet/gateway/config"
require "fleet/gateway/ids"
require "fleet/gateway/ingress"
require "fleet/gateway/launcher"
require "fleet/gateway/rate_limiter"
require "fleet/gateway/run_workflow"
require "fleet/gateway/slack/config"

module Fleet
  module Gateway
    # Process-wide wiring for the gateway controllers: configuration from the environment,
    # the registry store, the Temporal launcher (connected lazily on first use), and the
    # per-source rate limiter. Each collaborator can be replaced, which is how the Rails
    # initializer injects the application logger and request specs inject doubles.
    module Runtime
      class << self
        extend T::Sig

        sig { returns(Config) }
        def config
          @config ||= T.let(Config.from_env(ENV.to_h), T.nilable(Config))
        end

        sig { params(config: T.nilable(Config)).void }
        attr_writer :config

        sig { returns(Registry::Store) }
        def store
          @store ||= T.let(Registry::ActiveRecordStore.new, T.nilable(Registry::Store))
        end

        sig { params(store: T.nilable(Registry::Store)).void }
        attr_writer :store

        sig { returns(Launcher) }
        def launcher
          @launcher ||= T.let(connect_launcher, T.nilable(Launcher))
        end

        sig { params(launcher: T.nilable(Launcher)).void }
        attr_writer :launcher

        # The registry-backed limiter whenever a database is configured (shared by every
        # replica, design §8.8a); the in-memory bucket only for local runs without one.
        sig { returns(Limiter) }
        def rate_limiter
          @rate_limiter ||= T.let(build_rate_limiter, T.nilable(Limiter))
        end

        sig { params(rate_limiter: T.nilable(Limiter)).void }
        attr_writer :rate_limiter

        sig { returns(Log) }
        def logger
          @logger ||= T.let(Logger.new($stdout), T.nilable(Log))
        end

        sig { params(logger: T.nilable(Log)).void }
        attr_writer :logger

        sig { returns(Auth) }
        def auth
          Auth.new(secrets: config.webhook_secrets)
        end

        sig { returns(Authority) }
        def authority
          @authority ||= T.let(Authority.new(store: store, notifier: notifier, logger: logger,
                                             signal: ->(run_id, payload) { signal_approval(run_id, payload) }),
                               T.nilable(Authority))
        end

        # Delivers an `approval` signal to the workflow the run's row names (RunWorkflow);
        # false when the run has none running.
        sig { params(run_id: String, payload: T::Hash[String, T.untyped]).returns(T::Boolean) }
        def signal_approval(run_id, payload)
          run = store.get_run(run_id)
          return false if run.nil? || RunWorkflow.refusal(run, namespace: launcher.namespace)

          launcher.signal(T.must(run.workflow_id), "approval", payload)
        end

        # Where the gateway posts the approvals the OpenAPPA authority opens: the Slack sink
        # the control worker uses (the run's thread or output channel, else the log) when a
        # bot token is configured (SLACK_BOT_TOKEN, SLACK_API_URL), else the log.
        sig { returns(Control::Notifier) }
        def notifier
          @notifier ||= T.let(build_notifier(Slack::Config.from_env(ENV.to_h)), T.nilable(Control::Notifier))
        end

        sig { params(notifier: T.nilable(Control::Notifier)).void }
        attr_writer :notifier

        sig { params(authority: T.nilable(Authority)).void }
        attr_writer :authority

        sig { returns(Ingress) }
        def ingress
          Ingress.new(store: store, launcher: launcher, max_parallel: config.max_parallel, logger: logger,
                      platform_daily_usd_micros: config.platform_daily_usd_micros, team_caps: config.team_caps,
                      dedupe_window_ms: config.trigger_dedupe_hours * 3_600_000)
        end

        # Drops every memoized collaborator so the next access rebuilds from the environment.
        sig { void }
        def reset!
          @config = @store = @launcher = @rate_limiter = @logger = @authority = @notifier = nil
        end

        private

        sig { returns(Limiter) }
        def build_rate_limiter
          per_minute = config.rate_limit_per_minute
          return RateLimiter.new(per_minute: per_minute) if config.database_url.nil?

          RegistryRateLimiter.new(store: store, per_minute: per_minute)
        end

        sig { params(slack: Slack::Config).returns(Control::Notifier) }
        def build_notifier(slack)
          token = slack.bot_token
          return Control::Notifier.new if token.nil?

          client = Control::Slack::Client.new(token: token, base_url: slack.api_url)
          Control::Notifier.new(sink: Control::Notifier::SlackSink.new(client: client, store: store))
        end

        sig { returns(Launcher) }
        def connect_launcher
          client = Temporalio::Client.connect(config.temporal_address, config.temporal_namespace,
                                              interceptors: Telemetry.temporal_interceptors)
          Launcher.new(client: client, task_queue: config.task_queue, bundle_root: config.bundle_root)
        end
      end
    end
  end
end

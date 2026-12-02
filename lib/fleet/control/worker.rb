# typed: strict
# frozen_string_literal: true

require "logger"
require "temporalio/client"
require "temporalio/worker"
require "sorbet-runtime"
require "fleet/aws_credentials"
require "fleet/registry"
require "fleet/siem"
require "fleet/chargeback"
require "fleet/telemetry"
require "fleet/worker_health"
require "fleet/control/config"
require "fleet/control/components"
require "fleet/control/vault"
require "fleet/github_app"
require "fleet/control/slack"
require "fleet/control/notifier"
require "fleet/control/activities"
require "fleet/control/reaper"
require "fleet/control/schedules"
require "fleet/control/rollouts"
require "fleet/control/database_poller"
require "fleet/control/database_pollers"
require "fleet/control/queue_consumers"
require "fleet/control/sandbox/local_backend"
require "fleet/control/sandbox/kubernetes_backend"
require "fleet/control/sandbox/activities"

module Fleet
  module Control
    # Assembles the control worker (task queue "control", design §8.5) from a Config: the
    # registry store, the Vault client, the sandbox backends, and every activity plus the
    # reaper workflow. `bin/fleet-control` is a thin shell around `Worker.boot`.
    module Worker
      extend T::Sig

      TASK_QUEUE = "control"

      Connector = T.type_alias { T.proc.params(config: Config).returns(Temporalio::Client) }

      sig do
        params(config: Config, store: Registry::Store, vault: T.nilable(Vault), notifier: T.nilable(Notifier),
               backends: T.nilable(T::Hash[String, Sandbox::Backend])).returns(Components)
      end
      def self.components(config:, store:, vault: nil, notifier: nil, backends: nil)
        Components.new(config: config, store: store, vault: vault || default_vault(config),
                       backends: backends || default_backends(config), notifier: notifier || Notifier.new)
      end

      sig { params(config: Config).returns(T.nilable(Vault)) }
      def self.default_vault(config)
        return nil unless config.vault?

        address = T.must(config.vault_address)
        token = T.must(config.vault_token)
        Vault.new(address: address, token: token,
                  github: GithubApp.records(env: ENV.to_h, address: address, token: token),
                  tool_tokens: ToolTokens.new(vault: ::Vault::Client.new(address: address, token: token),
                                              path: ENV.fetch(ToolTokens::PATH_ENV, ToolTokens::DEFAULT_PATH)))
      end

      sig { params(config: Config).returns(T::Hash[String, Sandbox::Backend]) }
      def self.default_backends(config)
        backends = T.let({}, T::Hash[String, Sandbox::Backend])
        backends[Sandbox::LocalBackend::MODE] = Sandbox::LocalBackend.new(
          root: config.sandbox_root, sandbox_bin: config.sandbox_bin, ready_timeout: config.ready_timeout_seconds
        )
        backends[Sandbox::KubernetesBackend::MODE] = Sandbox::KubernetesBackend.new(config: config)
        backends
      end

      # Every control activity. `dbpoll.sync` needs a Temporal client to manage schedules,
      # so it is registered only when one is given (always, from `build`).
      sig do
        params(components: Components, client: T.nilable(Temporalio::Client))
          .returns(T::Array[Temporalio::Activity::Definition])
      end
      def self.activities(components, client: nil)
        store = components.store
        notifier = components.notifier
        poller = DatabasePoller.new(store: store, vault: components.vault, gateway: gateway_client(components.config))
        sync = client && DatabasePollerSyncActivity.new(client: client, store: store)
        [
          Sandbox::StartActivity.new(components: components),
          Sandbox::StopActivity.new(components: components),
          NotifyActivity.new(store: store, notifier: notifier),
          ApprovalRequestActivity.new(store: store, notifier: notifier),
          ApprovalDecisionActivity.new(store: store, notifier: notifier),
          CreateRunActivity.new(store: store, notifier: notifier),
          FinishRunActivity.new(store: store, notifier: notifier),
          CostSettleActivity.new(store: store, notifier: notifier),
          ReaperSweepActivity.new(reaper: reaper(components, client)),
          RolloutSweepActivity.new(manager: Rollout::Manager.new(store: store)),
          DatabasePollTickActivity.new(poller: poller),
          *sync
        ]
      end

      sig { params(components: Components, client: T.nilable(Temporalio::Client)).returns(Reaper) }
      def self.reaper(components, client)
        config = components.config
        Reaper.new(store: components.store, backends: components.backends, vault: components.vault,
                   workflows: client && WorkflowProbe.new(client: client),
                   grace_seconds: config.reaper_grace_seconds, pending_grace_ms: config.reaper_pending_grace_ms,
                   receipt_window_ms: config.trigger_dedupe_hours * 3_600_000,
                   stream_retention_ms: config.stream_retention_hours * 3_600_000)
      end

      sig { params(config: Config).returns(T.nilable(GatewayClient)) }
      def self.gateway_client(config)
        return nil unless config.gateway?

        GatewayClient.new(url: T.must(config.gateway_url), secret: T.must(config.database_trigger_secret))
      end

      # The queue consumers (design §7.5), or nil when the gateway URL or the `queue` source
      # secret is not configured. Each consumer reads SQS with Fleet's AWS credential chain.
      sig do
        params(config: Config, store: Registry::Store, env: T::Hash[String, T.nilable(String)], logger: Logger)
          .returns(T.nilable(QueueConsumers))
      end
      def self.queue_consumers(config, store:, env:, logger:)
        return nil unless config.queue_triggers?

        gateway = GatewayClient.new(url: T.must(config.gateway_url), secret: T.must(config.queue_trigger_secret),
                                    path_prefix: GatewayClient::QUEUE_PATH_PREFIX)
        credentials = AwsCredentials.resolve(env, session_name: AwsCredentials.session_name("fleet-control"),
                                                  logger: logger)
        factory = lambda do |target|
          # Loaded here, not at the top: aws-sdk-sqs pulls in aws-sdk-core, which `require
          # "fleet"` (the CLI) must not load.
          require "fleet/control/queue_sources/sqs"
          source = QueueSources::Sqs.build(target.trigger, credentials: credentials, env: env)
          QueueConsumer.new(target: target, source: source, gateway: gateway, logger: logger)
        end
        QueueConsumers.new(store: store, logger: logger, factory: factory,
                           sync_interval_ms: config.queue_sync_seconds * 1000)
      end

      sig { params(client: Temporalio::Client, components: Components).returns(Temporalio::Worker) }
      def self.build(client:, components:)
        Temporalio::Worker.new(client: client, task_queue: TASK_QUEUE,
                               activities: activities(components, client: client),
                               workflows: [ReaperWorkflow, DatabasePollWorkflow, DatabasePollerSyncWorkflow,
                                           RolloutSweepWorkflow])
      end

      # Picks the registry: Postgres through ActiveRecordStore (the Rails control plane's
      # store) when DATABASE_URL is set and that class is loaded, the in-memory store
      # otherwise (local runs, tests).
      sig { params(config: Config).returns(Registry::Store) }
      def self.store_for(config)
        url = config.database_url
        if url && Registry.const_defined?(:ActiveRecordStore)
          # The constant is looked up dynamically on purpose: this file must load without it.
          T.unsafe(Registry.const_get(:ActiveRecordStore)).connect(url) # rubocop:disable Sorbet/ConstantsFromStrings
        else
          Registry::MemoryStore.new
        end
      end

      sig { returns(Connector) }
      def self.default_connector
        lambda do |config|
          Temporalio::Client.connect(config.temporal_address, config.temporal_namespace,
                                     interceptors: Telemetry.temporal_interceptors)
        end
      end

      # Process entrypoint: connect, make sure the reaper schedule exists, poll until a
      # shutdown signal. Returns the exit code.
      sig { params(env: T::Hash[String, T.nilable(String)], logger: Logger, connect: Connector).returns(Integer) }
      def self.boot(env: ENV.to_h, logger: Logger.new($stdout), connect: default_connector)
        config = Config.from_env(env)
        Telemetry.setup(service_name: "fleet-control", env: env)
        store = store_for(config)
        client = connect.call(config)
        notifier = notifier_for(env, store: store, logger: logger)
        components = components(config: config, store: store, notifier: notifier)
        ensure_schedules(client, env)
        worker = build(client: client, components: components)
        consumers = queue_consumers(config, store: store, env: env, logger: logger)
        consumers&.start
        logger.info("fleet-control polling #{TASK_QUEUE} on #{config.temporal_address}/#{config.temporal_namespace} " \
                    "(sandbox mode #{config.sandbox_mode}, vault #{config.vault? ? 'on' : 'off'}, " \
                    "notifier #{notifier.sink.name}, database pollers #{config.gateway? ? 'on' : 'off'}, " \
                    "queue consumers #{consumers ? 'on' : 'off'})")
        siem = Siem.start(env: env, feed: siem_feed(store), logger: logger)
        chargeback = Chargeback.start(env: env, feed: chargeback_feed(store), logger: logger)
        run_with_health(worker, env: env, logger: logger)
        0
      ensure
        consumers&.stop
        siem&.stop
        chargeback&.stop
      end

      # Runs the worker until INT/TERM, serving the liveness endpoint (FLEET_HEALTH_PORT,
      # Fleet::WorkerHealth) while it polls.
      sig { params(worker: Temporalio::Worker, env: T::Hash[String, T.nilable(String)], logger: Logger).void }
      def self.run_with_health(worker, env:, logger:)
        health = WorkerHealth.start(env: env, worker: "fleet-control", logger: logger)
        begin
          # No block: run until INT/TERM. (T.unsafe because the SDK sig types the blockless
          # return as the block's type parameter.)
          T.unsafe(worker).run(shutdown_signals: %w[INT TERM])
        ensure
          health&.stop
        end
      end

      # The platform's Temporal schedules: the reaper, database-poller sync, and rollout checks.
      sig { params(client: Temporalio::Client, env: T::Hash[String, T.nilable(String)]).void }
      def self.ensure_schedules(client, env)
        Schedules.ensure_reaper(client)
        DatabasePollers.ensure_sync(client)
        Rollouts.ensure_schedule(client, every: Rollouts.interval_seconds(env))
      end

      # SIEM export reads the Postgres audit trail; the in-memory registry has none to export.
      sig { params(store: Registry::Store).returns(T.nilable(Siem::Feed)) }
      def self.siem_feed(store)
        store.is_a?(Registry::ActiveRecordStore) ? store.siem_feed : nil
      end

      # Closed chargeback statements live only in the Postgres registry.
      sig { params(store: Registry::Store).returns(T.nilable(Chargeback::Feed)) }
      def self.chargeback_feed(store)
        store.is_a?(Registry::ActiveRecordStore) ? store.chargeback_feed : nil
      end

      # The Slack sink when SLACK_BOT_TOKEN is set (design §14), the logger sink otherwise.
      # SLACK_API_URL overrides the Web API root (an e2e stub).
      # The token goes straight into the client and is never logged.
      sig { params(env: T::Hash[String, T.nilable(String)], store: Registry::Store, logger: Logger).returns(Notifier) }
      def self.notifier_for(env, store:, logger:)
        token = env["SLACK_BOT_TOKEN"].to_s.strip
        return Notifier.new(sink: Notifier::LoggerSink.new(logger: logger)) if token.empty?

        base_url = env["SLACK_API_URL"].to_s.strip
        base_url = Slack::Client::BASE_URL if base_url.empty?
        Notifier.new(sink: Notifier::SlackSink.new(client: Slack::Client.new(token: token, base_url: base_url),
                                                   store: store, fallback: Notifier::LoggerSink.new(logger: logger)))
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "logger"
require "ruby_llm"
require "temporalio/client"
require "temporalio/converters"
require "temporalio/worker"
require "fleet/aws_credentials"
require "fleet/registry"
require "fleet/telemetry"
require "fleet/worker_health"
require "fleet/workflows/activity_catalog"
require "fleet/workflows/agent_run_workflow"
require "fleet/brain/activities"
require "fleet/brain/codec"
require "fleet/brain/model_router"
require "fleet/brain/registry_refresh"

module Fleet
  module Brain
    # Boots the brain worker: provider config from the environment, model registry refresh
    # with a persisted fallback, the registry store, the router, and a Temporal worker on
    # the "brain" task queue running AgentRunWorkflow plus every brain activity.
    module Worker
      extend T::Sig

      class Config < T::Struct
        const :temporal_address, String, default: "localhost:7233"
        const :temporal_namespace, String, default: "default"
        const :task_queue, String, default: Workflows::ActivityCatalog::BRAIN_QUEUE
        const :database_url, T.nilable(String), default: nil
        const :anthropic_api_key, T.nilable(String), default: nil
        const :openai_api_key, T.nilable(String), default: nil
        # Provider API bases; unset means the provider's public endpoint. Pointing them
        # elsewhere reaches a proxy or, in end-to-end tests, a fake provider.
        const :anthropic_api_base, T.nilable(String), default: nil
        const :openai_api_base, T.nilable(String), default: nil
        const :gemini_api_key, T.nilable(String), default: nil
        const :gemini_api_base, T.nilable(String), default: nil
        # Bedrock signs with the AWS credential chain (static keys, IRSA web identity, Pod
        # Identity); the static keys are also handed to RubyLLM for its registry refresh.
        # The API base reaches a VPC endpoint or a fake.
        const :aws_credentials, T.nilable(AwsCredentials::Source), default: nil
        const :bedrock_access_key_id, T.nilable(String), default: nil
        const :bedrock_secret_access_key, T.nilable(String), default: nil
        const :bedrock_session_token, T.nilable(String), default: nil
        const :bedrock_region, T.nilable(String), default: nil
        const :bedrock_api_base, T.nilable(String), default: nil
        const :registry_snapshot_path, String, default: "tmp/models.json"
        const :model_config_path, String, default: ModelConfig::DEFAULT_PATH
        const :bundle_root, String, default: "bundles" # relative bundle URIs, for subagent.prepare
      end

      sig { params(env: T::Hash[String, T.nilable(String)], logger: Logger).returns(Config) }
      def self.config_from_env(env, logger: Logger.new(IO::NULL))
        Config.new(
          temporal_address: env["TEMPORAL_ADDRESS"] || "localhost:7233",
          temporal_namespace: env["TEMPORAL_NAMESPACE"] || "default",
          task_queue: env["FLEET_BRAIN_TASK_QUEUE"] || Workflows::ActivityCatalog::BRAIN_QUEUE,
          database_url: env["DATABASE_URL"],
          anthropic_api_key: env["ANTHROPIC_API_KEY"], openai_api_key: env["OPENAI_API_KEY"],
          anthropic_api_base: env["ANTHROPIC_API_BASE"], openai_api_base: env["OPENAI_API_BASE"],
          gemini_api_key: env["GEMINI_API_KEY"], gemini_api_base: env["GEMINI_API_BASE"],
          bedrock_access_key_id: env["AWS_ACCESS_KEY_ID"], bedrock_secret_access_key: env["AWS_SECRET_ACCESS_KEY"],
          bedrock_session_token: env["AWS_SESSION_TOKEN"], bedrock_region: AwsCredentials.region(env),
          bedrock_api_base: env["BEDROCK_API_BASE"],
          aws_credentials: AwsCredentials.resolve(env, session_name: AwsCredentials.session_name("fleet-brain"),
                                                       logger: logger),
          registry_snapshot_path: env["FLEET_MODEL_REGISTRY_PATH"] || "tmp/models.json",
          model_config_path: env["FLEET_MODEL_CONFIG"] || ModelConfig::DEFAULT_PATH,
          bundle_root: env["FLEET_BUNDLE_ROOT"] || "bundles"
        )
      end

      sig { params(config: Config).void }
      def self.configure_llm(config)
        RubyLLM.configure do |c|
          c.anthropic_api_key = config.anthropic_api_key
          c.openai_api_key = config.openai_api_key
          c.anthropic_api_base = config.anthropic_api_base
          c.openai_api_base = config.openai_api_base
          c.gemini_api_key = config.gemini_api_key
          c.gemini_api_base = config.gemini_api_base
          c.bedrock_api_key = config.bedrock_access_key_id
          c.bedrock_secret_key = config.bedrock_secret_access_key
          c.bedrock_session_token = config.bedrock_session_token
          c.bedrock_region = config.bedrock_region
          c.bedrock_api_base = config.bedrock_api_base
          c.log_level = Logger::WARN
        end
        Providers::Bedrock.credential_source = config.aws_credentials
      end

      # The database-backed registry is built by the control plane; without it (or without
      # DATABASE_URL) the worker runs on the in-memory store, which is only useful locally.
      sig { params(config: Config, logger: Logger).returns(Registry::Store) }
      def self.registry_for(config, logger:)
        url = config.database_url
        if url && defined?(Fleet::Registry::ActiveRecordStore)
          Fleet::Registry::ActiveRecordStore.connect(url)
        else
          logger.warn("DATABASE_URL set but Fleet::Registry::ActiveRecordStore is not loaded") if url
          logger.warn("using the in-memory registry: runs are not durable across restarts")
          Registry::MemoryStore.new
        end
      end

      sig { params(config: Config).returns(Temporalio::Client) }
      def self.connect(config)
        Temporalio::Client.connect(
          config.temporal_address, config.temporal_namespace,
          data_converter: Temporalio::Converters::DataConverter.new(payload_codec: Codec.new),
          interceptors: Telemetry.temporal_interceptors
        )
      end

      sig do
        params(client: Temporalio::Client, registry: Registry::Store, router: ModelRouter, task_queue: String,
               bundle_root: T.nilable(String)).returns(Temporalio::Worker)
      end
      def self.build(client:, registry:, router:, task_queue: Workflows::ActivityCatalog::BRAIN_QUEUE,
                     bundle_root: nil)
        Temporalio::Worker.new(
          client: client, task_queue: task_queue,
          workflows: [Workflows::AgentRunWorkflow],
          activities: Activities.all(registry: registry, router: router, bundle_root: bundle_root),
          # Required whenever a payload codec is configured and workflows run on threads.
          workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
        )
      end

      # Full boot. Returns the worker; runs it (blocking) unless `run: false`.
      sig { params(env: T::Hash[String, T.nilable(String)], logger: Logger, run: T::Boolean).returns(Temporalio::Worker) }
      def self.boot(env: ENV.to_h, logger: Logger.new($stdout), run: true)
        config = config_from_env(env, logger: logger)
        Telemetry.setup(service_name: "fleet-brain", env: env)
        configure_llm(config)
        logger.info("AWS credentials for Bedrock: #{config.aws_credentials&.description || 'none'}")
        RegistryRefresh.run(path: config.registry_snapshot_path, logger: logger)
        registry = registry_for(config, logger: logger)
        router = ModelRouter.new(models: ModelConfig.load(config.model_config_path), env: env, logger: logger)
        worker = build(client: connect(config), registry: registry, router: router, task_queue: config.task_queue,
                       bundle_root: config.bundle_root)
        logger.info("brain worker polling #{config.task_queue} at #{config.temporal_address}/" \
                    "#{config.temporal_namespace}")
        run_with_health(worker, env: env, logger: logger) if run
        worker
      end

      # Runs the worker until INT/TERM, serving the liveness endpoint (FLEET_HEALTH_PORT,
      # Fleet::WorkerHealth) while it polls.
      sig { params(worker: Temporalio::Worker, env: T::Hash[String, T.nilable(String)], logger: Logger).void }
      def self.run_with_health(worker, env:, logger:)
        health = WorkerHealth.start(env: env, worker: "fleet-brain", logger: logger)
        begin
          worker.run(shutdown_signals: %w[INT TERM])
        ensure
          health&.stop
        end
      end
    end
  end
end

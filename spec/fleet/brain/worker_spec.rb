# typed: false
# frozen_string_literal: true

require "logger"
require "fleet/brain"

RSpec.describe Fleet::Brain::Worker do
  let(:log) { StringIO.new }
  let(:logger) { Logger.new(log) }

  describe ".config_from_env" do
    it "uses defaults when the environment is empty" do
      config = described_class.config_from_env({})
      expect(config.serialize).to include("temporal_address" => "localhost:7233", "temporal_namespace" => "default",
                                          "task_queue" => "brain", "registry_snapshot_path" => "tmp/models.json",
                                          "bundle_root" => "bundles")
      expect(config.database_url).to be_nil
      expect(config.model_config_path).to eq(Fleet::ModelConfig::DEFAULT_PATH)
    end

    it "reads overrides, including the model config path" do
      config = described_class.config_from_env(
        { "TEMPORAL_ADDRESS" => "temporal:7233", "TEMPORAL_NAMESPACE" => "prod", "FLEET_BRAIN_TASK_QUEUE" => "brain-eu",
          "DATABASE_URL" => "postgres://x", "ANTHROPIC_API_KEY" => "k",
          "FLEET_MODEL_REGISTRY_PATH" => "/var/models.json", "OPENAI_API_KEY" => "o",
          "FLEET_MODEL_CONFIG" => "/etc/fleet/models.yaml", "FLEET_BUNDLE_ROOT" => "/srv/bundles",
          "ANTHROPIC_API_BASE" => "http://fake:8080", "OPENAI_API_BASE" => "http://fake:8080/v1",
          "GEMINI_API_KEY" => "g", "GEMINI_API_BASE" => "http://fake:8080/gemini", "AWS_ACCESS_KEY_ID" => "AKID",
          "AWS_SECRET_ACCESS_KEY" => "secret", "AWS_SESSION_TOKEN" => "session", "AWS_REGION" => "eu-west-1",
          "BEDROCK_API_BASE" => "http://fake:8080" }
      )
      expect(config).to have_attributes(gemini_api_key: "g", gemini_api_base: "http://fake:8080/gemini",
                                        bedrock_access_key_id: "AKID", bedrock_secret_access_key: "secret",
                                        bedrock_session_token: "session", bedrock_region: "eu-west-1",
                                        bedrock_api_base: "http://fake:8080")
      expect(config.serialize).to include("temporal_address" => "temporal:7233", "temporal_namespace" => "prod",
                                          "task_queue" => "brain-eu", "database_url" => "postgres://x",
                                          "anthropic_api_key" => "k", "registry_snapshot_path" => "/var/models.json")
      expect(config.openai_api_key).to eq("o")
      expect(config).to have_attributes(anthropic_api_base: "http://fake:8080", openai_api_base: "http://fake:8080/v1")
      expect(config.model_config_path).to eq("/etc/fleet/models.yaml")
      expect(config.bundle_root).to eq("/srv/bundles")
      expect(config.aws_credentials.description).to eq("static keys (AWS_ACCESS_KEY_ID)")
    end

    it "resolves IRSA web identity into a credential source named after the brain, with no static keys" do
      config = described_class.config_from_env(
        { "AWS_ROLE_ARN" => "arn:aws:iam::111122223333:role/fleet-brain", "AWS_DEFAULT_REGION" => "eu-west-1",
          "AWS_WEB_IDENTITY_TOKEN_FILE" => "/var/run/secrets/eks.amazonaws.com/serviceaccount/token" },
        logger: logger
      )
      expect(config).to have_attributes(bedrock_access_key_id: nil, bedrock_region: "eu-west-1")
      fetcher = config.aws_credentials.instance_variable_get(:@fetcher)
      expect(fetcher).to be_a(Fleet::AwsCredentials::WebIdentity)
      expect(fetcher.session_name).to start_with("fleet-brain-")
      expect(described_class.config_from_env({}).aws_credentials).to be_nil
    end
  end

  describe ".configure_llm" do
    it "hands the AWS credential source to the Bedrock provider" do
      source = Fleet::AwsCredentials.resolve({ "AWS_ACCESS_KEY_ID" => "AKID", "AWS_SECRET_ACCESS_KEY" => "s" },
                                             session_name: "s")
      described_class.configure_llm(described_class::Config.new(aws_credentials: source))
      expect(Fleet::Brain::Providers::Bedrock.credential_source).to be(source)
      described_class.configure_llm(described_class::Config.new)
      expect(Fleet::Brain::Providers::Bedrock.credential_source).to be_nil
    end

    it "sets the provider keys on RubyLLM" do
      described_class.configure_llm(described_class::Config.new(anthropic_api_key: "sk-test", openai_api_key: "sk-o",
                                                                openai_api_base: "http://fake/v1",
                                                                bedrock_access_key_id: "AKID",
                                                                bedrock_secret_access_key: "secret",
                                                                bedrock_region: "us-east-1",
                                                                bedrock_api_base: "http://fake"))
      expect(RubyLLM.config.anthropic_api_key).to eq("sk-test")
      expect(RubyLLM.config.openai_api_key).to eq("sk-o")
      expect(RubyLLM.config.openai_api_base).to eq("http://fake/v1")
      expect(RubyLLM.config).to have_attributes(bedrock_api_key: "AKID", bedrock_secret_key: "secret",
                                                bedrock_region: "us-east-1", bedrock_api_base: "http://fake")
    ensure
      RubyLLM.config.openai_api_base = nil
      RubyLLM.config.bedrock_api_key = nil
      RubyLLM.config.bedrock_secret_key = nil
      RubyLLM.config.bedrock_region = nil
      RubyLLM.config.bedrock_api_base = nil
      expect(RubyLLM.config.log_level).to eq(Logger::WARN)
    end
  end

  describe ".registry_for" do
    it "uses the in-memory store without DATABASE_URL" do
      store = described_class.registry_for(described_class::Config.new, logger: logger)
      expect(store).to be_a(Fleet::Registry::MemoryStore)
      expect(log.string).to include("in-memory registry")
    end

    it "warns when DATABASE_URL is set but the database store is not loaded" do
      hide_const("Fleet::Registry::ActiveRecordStore")
      store = described_class.registry_for(described_class::Config.new(database_url: "postgres://x"), logger: logger)
      expect(store).to be_a(Fleet::Registry::MemoryStore)
      expect(log.string).to include("ActiveRecordStore is not loaded")
    end

    it "connects the database store when it is loaded" do
      db_store = Class.new(Fleet::Registry::Store)
      stub_const("Fleet::Registry::ActiveRecordStore", db_store)
      connected = Fleet::Registry::MemoryStore.new
      allow(db_store).to receive(:connect).with("postgres://x").and_return(connected)
      expect(described_class.registry_for(described_class::Config.new(database_url: "postgres://x"), logger: logger))
        .to be(connected)
    end
  end

  describe ".connect" do
    it "connects with the codec-bearing data converter" do
      client = Temporalio::Client.allocate
      allow(Temporalio::Client).to receive(:connect) do |address, namespace, data_converter:, interceptors:|
        expect([address, namespace]).to eq(["localhost:7233", "default"])
        expect(data_converter.payload_codec).to be_a(Fleet::Brain::Codec)
        expect(interceptors).to eq([])
        client
      end
      expect(described_class.connect(described_class::Config.new)).to be(client)
    end
  end

  describe ".build" do
    it "registers the workflow, every brain activity and the codec thread pool" do
      client = Temporalio::Client.allocate
      worker = Temporalio::Worker.allocate
      allow(Temporalio::Worker).to receive(:new) do |**options|
        expect(options[:client]).to be(client)
        task_queue, workflows, activities = options.values_at(:task_queue, :workflows, :activities)
        workflow_payload_codec_thread_pool = options[:workflow_payload_codec_thread_pool]
        expect(task_queue).to eq("brain")
        expect(workflows).to eq([Fleet::Workflows::AgentRunWorkflow])
        expect(activities.size).to eq(Fleet::Workflows::ActivityCatalog::BRAIN_ACTIVITIES.size)
        expect(workflow_payload_codec_thread_pool).to be(Temporalio::Worker::ThreadPool.default)
        worker
      end
      router = Fleet::Brain::ModelRouter.new
      expect(described_class.build(client: client, registry: Fleet::Registry::MemoryStore.new, router: router))
        .to be(worker)
    end
  end

  describe ".boot" do
    let(:worker) { Temporalio::Worker.allocate }

    before do
      allow(worker).to receive(:run)
      allow(Fleet::Brain::RegistryRefresh).to receive(:run).and_return(true)
      allow(described_class).to receive_messages(connect: Temporalio::Client.allocate, build: worker)
    end

    it "wires everything and runs the worker" do
      expect(described_class.boot(env: { "ANTHROPIC_API_KEY" => "k" }, logger: logger)).to be(worker)
      expect(Fleet::Brain::RegistryRefresh).to have_received(:run).with(path: "tmp/models.json", logger: logger)
      expect(described_class).to have_received(:build).with(hash_including(task_queue: "brain"))
      expect(worker).to have_received(:run).with(shutdown_signals: %w[INT TERM])
      expect(log.string).to include("brain worker polling brain at localhost:7233/default")
      expect(log.string).to include("AWS credentials for Bedrock: none")
    end

    it "logs where Bedrock's AWS credentials come from" do
      described_class.boot(env: { "AWS_ROLE_ARN" => "arn:aws:iam::111122223333:role/b",
                                  "AWS_WEB_IDENTITY_TOKEN_FILE" => "/t" }, logger: logger, run: false)
      expect(log.string)
        .to include("AWS credentials for Bedrock: web identity (role arn:aws:iam::111122223333:role/b, token file /t)")
    ensure
      Fleet::Brain::Providers::Bedrock.credential_source = nil
    end

    it "serves the health check on FLEET_HEALTH_PORT while the worker runs, and stops it after" do
      health = instance_double(Fleet::WorkerHealth, stop: nil)
      allow(Fleet::WorkerHealth).to receive(:start).and_return(health)
      env = { "FLEET_HEALTH_PORT" => "8081" }
      described_class.boot(env: env, logger: logger)
      expect(Fleet::WorkerHealth).to have_received(:start).with(env: env, worker: "fleet-brain", logger: logger)
      expect(worker).to have_received(:run)
      expect(health).to have_received(:stop)
    end

    it "stops the health check when the worker fails" do
      health = instance_double(Fleet::WorkerHealth, stop: nil)
      allow(Fleet::WorkerHealth).to receive(:start).and_return(health)
      allow(worker).to receive(:run).and_raise(RuntimeError, "poller died")
      expect { described_class.boot(env: { "FLEET_HEALTH_PORT" => "8081" }, logger: logger) }
        .to raise_error(RuntimeError, "poller died")
      expect(health).to have_received(:stop)
    end

    it "can build without running" do
      described_class.boot(env: {}, logger: logger, run: false)
      expect(worker).not_to have_received(:run)
    end
  end
end

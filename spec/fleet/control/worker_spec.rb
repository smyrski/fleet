# typed: false
# frozen_string_literal: true

require "stringio"
require "fleet/control/worker"

RSpec.describe Fleet::Control::Worker do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:client) { typed_double(Temporalio::Client, namespace: "default") }

  describe ".components" do
    it "builds both backends and no Vault by default" do
      components = described_class.components(config: Fleet::Control::Config.new, store: store)
      expect(components.backends.keys).to contain_exactly("local", "kubernetes")
      expect(components.vault).to be_nil
      expect(components.notifier).to be_a(Fleet::Control::Notifier)
    end

    it "builds a Vault client when configured and accepts overrides" do
      config = Fleet::Control::Config.new(vault_address: "http://v:8200", vault_token: "s.t")
      components = described_class.components(config: config, store: store)
      expect(components.vault).to be_a(Fleet::Control::Vault)
      backend = typed_double(Fleet::Control::Sandbox::Backend)
      custom = described_class.components(config: config, store: store, vault: components.vault,
                                          notifier: Fleet::Control::Notifier.new, backends: { "x" => backend })
      expect(custom.backends).to eq("x" => backend)
    end
  end

  describe ".activities" do
    it "registers every control activity under its wire name" do
      components = described_class.components(config: Fleet::Control::Config.new, store: store)
      names = described_class.activities(components).map { |a| Temporalio::Activity::Definition::Info.from_activity(a).name }
      expect(names).to eq(%w[sandbox.start sandbox.stop notify.message approval.request approval.record_decision
                             registry.create_run registry.finish_run cost.settle reaper.sweep rollout.sweep
                             dbpoll.tick])
      with_client = described_class.activities(components, client: client)
      expect(Temporalio::Activity::Definition::Info.from_activity(with_client.last).name).to eq("dbpoll.sync")
    end

    it "gives the poller a gateway client only when the gateway is configured" do
      expect(described_class.gateway_client(Fleet::Control::Config.new)).to be_nil
      config = Fleet::Control::Config.new(gateway_url: "http://gw:8080", database_trigger_secret: "s")
      expect(described_class.gateway_client(config)).to be_a(Fleet::Control::GatewayClient)
    end
  end

  describe ".build" do
    it "creates a worker on the control queue with the reaper workflow" do
      worker = typed_double(Temporalio::Worker)
      allow(Temporalio::Worker).to receive(:new).and_return(worker)
      components = described_class.components(config: Fleet::Control::Config.new, store: store)
      expect(described_class.build(client: client, components: components)).to be(worker)
      expect(Temporalio::Worker).to have_received(:new).with(client: client, task_queue: "control",
                                                             activities: kind_of(Array),
                                                             workflows: [Fleet::Control::ReaperWorkflow,
                                                                         Fleet::Control::DatabasePollWorkflow,
                                                                         Fleet::Control::DatabasePollerSyncWorkflow,
                                                                         Fleet::Control::RolloutSweepWorkflow])
    end
  end

  describe ".store_for" do
    it "uses the memory store without DATABASE_URL or without the ActiveRecord store loaded" do
      expect(described_class.store_for(Fleet::Control::Config.new)).to be_a(Fleet::Registry::MemoryStore)
      # Rails specs in the same process load the ActiveRecord store; simulate its absence.
      allow(Fleet::Registry).to receive(:const_defined?).with(:ActiveRecordStore).and_return(false)
      with_db = Fleet::Control::Config.new(database_url: "postgres://db/fleet")
      expect(described_class.store_for(with_db)).to be_a(Fleet::Registry::MemoryStore)
    end

    it "connects the ActiveRecord store when it is loaded" do
      connected = Fleet::Registry::MemoryStore.new
      ar_store = Class.new do
        define_singleton_method(:connect) do |url|
          url == "postgres://db/fleet" ? connected : nil
        end
      end
      stub_const("Fleet::Registry::ActiveRecordStore", ar_store)
      config = Fleet::Control::Config.new(database_url: "postgres://db/fleet")
      expect(described_class.store_for(config)).to be(connected)
    end
  end

  describe ".notifier_for" do
    it "uses the Slack sink when a bot token is set and the logger sink otherwise" do
      slack = described_class.notifier_for({ "SLACK_BOT_TOKEN" => " xoxb-1 " }, store: store, logger: Logger.new(nil))
      expect(slack.sink).to be_a(Fleet::Control::Notifier::SlackSink)
      stubbed = described_class.notifier_for({ "SLACK_BOT_TOKEN" => "t", "SLACK_API_URL" => "http://stub/api" },
                                             store: store, logger: Logger.new(nil))
      expect(stubbed.sink.instance_variable_get(:@client).inspect).to include("base_url=http://stub/api")
      expect(described_class.notifier_for({ "SLACK_BOT_TOKEN" => " " }, store: store, logger: Logger.new(nil)).sink)
        .to be_a(Fleet::Control::Notifier::LoggerSink)
      expect(described_class.notifier_for({}, store: store, logger: Logger.new(nil)).sink.name).to eq("logger")
    end
  end

  describe ".boot" do
    it "connects, ensures the reaper schedule, and runs the worker until shutdown" do
      worker = typed_double(Temporalio::Worker, run: nil)
      allow(Temporalio::Worker).to receive(:new).and_return(worker)
      allow(Fleet::Control::Schedules).to receive(:ensure_reaper)
      allow(Fleet::Control::DatabasePollers).to receive(:ensure_sync)
      allow(Fleet::Control::Rollouts).to receive(:ensure_schedule)
      log = StringIO.new
      seen = nil
      connector = lambda do |config|
        seen = config
        client
      end
      code = described_class.boot(env: { "TEMPORAL_ADDRESS" => "t:7233", "FLEET_SANDBOX_MODE" => "kubernetes",
                                         "FLEET_ROLLOUT_SWEEP_SECONDS" => "5" },
                                  logger: Logger.new(log), connect: connector)
      expect(code).to eq(0)
      expect(seen.temporal_address).to eq("t:7233")
      expect(Fleet::Control::Schedules).to have_received(:ensure_reaper).with(client)
      expect(Fleet::Control::DatabasePollers).to have_received(:ensure_sync).with(client)
      expect(Fleet::Control::Rollouts).to have_received(:ensure_schedule).with(client, every: 5)
      expect(worker).to have_received(:run).with(shutdown_signals: %w[INT TERM])
      expect(log.string).to include("polling control on t:7233/default (sandbox mode kubernetes, vault off, " \
                                    "notifier logger, database pollers off, queue consumers off)")
    end

    it "reports Vault as on when configured" do
      worker = typed_double(Temporalio::Worker, run: nil)
      allow(Temporalio::Worker).to receive(:new).and_return(worker)
      allow(Fleet::Control::Schedules).to receive(:ensure_reaper)
      allow(Fleet::Control::DatabasePollers).to receive(:ensure_sync)
      allow(Fleet::Control::Rollouts).to receive(:ensure_schedule)
      log = StringIO.new
      described_class.boot(env: { "VAULT_ADDR" => "http://v:8200", "VAULT_TOKEN" => "s.t",
                                  "FLEET_GATEWAY_URL" => "http://gw", "FLEET_DATABASE_TRIGGER_SECRET" => "s" },
                           logger: Logger.new(log), connect: ->(_config) { client })
      expect(log.string).to include("vault on, notifier logger, database pollers on")
    end

    it "runs the queue consumers beside the worker when the queue secret is set, and stops them at shutdown" do
      worker = typed_double(Temporalio::Worker, run: nil)
      allow(Temporalio::Worker).to receive(:new).and_return(worker)
      allow(Fleet::Control::Schedules).to receive(:ensure_reaper)
      allow(Fleet::Control::DatabasePollers).to receive(:ensure_sync)
      allow(Fleet::Control::Rollouts).to receive(:ensure_schedule)
      consumers = instance_double(Fleet::Control::QueueConsumers, start: nil, stop: nil)
      allow(Fleet::Control::QueueConsumers).to receive(:new).and_return(consumers)
      log = StringIO.new
      described_class.boot(env: { "FLEET_GATEWAY_URL" => "http://gw", "FLEET_QUEUE_TRIGGER_SECRET" => "q" },
                           logger: Logger.new(log), connect: ->(_config) { client })
      expect(log.string).to include("database pollers off, queue consumers on)")
      expect(consumers).to have_received(:start)
      expect(consumers).to have_received(:stop)
    end

    it "builds each queue consumer on SQS with the gateway's queue path and Fleet's AWS credentials" do
      env = { "FLEET_GATEWAY_URL" => "http://gw", "FLEET_QUEUE_TRIGGER_SECRET" => "q",
              "AWS_ACCESS_KEY_ID" => "AKIA", "AWS_SECRET_ACCESS_KEY" => "s" }
      config = Fleet::Control::Config.from_env(env, values_path: "/nonexistent/values.yaml")
      store = Fleet::Registry::MemoryStore.new
      expect(described_class.queue_consumers(Fleet::Control::Config.new, store: store, env: env,
                                                                         logger: Logger.new(nil))).to be_nil
      supervisor = described_class.queue_consumers(config, store: store, env: env, logger: Logger.new(nil))
      trigger = { "type" => "queue", "queue" => "https://sqs.us-east-1.amazonaws.com/123456789012/q" }
      target = Fleet::Control::QueueConsumer::Target.new(
        agent: Fleet::Contracts::AgentRef.new(team: "t", name: "a"), index: 0,
        trigger: Fleet::Schema::QueueTrigger.parse(trigger), config: trigger
      )
      consumer = supervisor.instance_variable_get(:@factory).call(target)
      expect(consumer.instance_variable_get(:@source)).to be_a(Fleet::Control::QueueSources::Sqs)
      expect(consumer.instance_variable_get(:@gateway).instance_variable_get(:@path_prefix)).to eq("/webhooks/queue")
    end

    it "serves the health check on FLEET_HEALTH_PORT while the worker runs, and stops it at shutdown" do
      worker = typed_double(Temporalio::Worker, run: nil)
      allow(Temporalio::Worker).to receive(:new).and_return(worker)
      allow(Fleet::Control::Schedules).to receive(:ensure_reaper)
      allow(Fleet::Control::DatabasePollers).to receive(:ensure_sync)
      allow(Fleet::Control::Rollouts).to receive(:ensure_schedule)
      health = instance_double(Fleet::WorkerHealth, stop: nil)
      allow(Fleet::WorkerHealth).to receive(:start).and_return(health)
      env = { "FLEET_HEALTH_PORT" => "8081" }
      described_class.boot(env: env, logger: Logger.new(StringIO.new), connect: ->(_config) { client })
      expect(Fleet::WorkerHealth).to have_received(:start)
        .with(env: env, worker: "fleet-control", logger: kind_of(Logger))
      expect(worker).to have_received(:run)
      expect(health).to have_received(:stop)
    end

    it "runs SIEM export beside the worker and stops it at shutdown" do
      worker = typed_double(Temporalio::Worker, run: nil)
      allow(Temporalio::Worker).to receive(:new).and_return(worker)
      allow(Fleet::Control::Schedules).to receive(:ensure_reaper)
      allow(Fleet::Control::DatabasePollers).to receive(:ensure_sync)
      allow(Fleet::Control::Rollouts).to receive(:ensure_schedule)
      runner = instance_double(Fleet::Siem::Runner, stop: nil)
      allow(Fleet::Siem).to receive(:start).and_return(runner)
      env = { "FLEET_SIEM_URL" => "http://siem/in" }
      described_class.boot(env: env, logger: Logger.new(StringIO.new), connect: ->(_config) { client })
      expect(Fleet::Siem).to have_received(:start).with(env: env, feed: nil, logger: kind_of(Logger))
      expect(runner).to have_received(:stop)
    end

    it "runs the chargeback push beside the worker and stops it at shutdown" do
      worker = typed_double(Temporalio::Worker, run: nil)
      allow(Temporalio::Worker).to receive(:new).and_return(worker)
      allow(Fleet::Control::Schedules).to receive(:ensure_reaper)
      allow(Fleet::Control::DatabasePollers).to receive(:ensure_sync)
      allow(Fleet::Control::Rollouts).to receive(:ensure_schedule)
      runner = instance_double(Fleet::Siem::Runner, stop: nil)
      allow(Fleet::Chargeback).to receive(:start).and_return(runner)
      env = { "FLEET_CHARGEBACK_URL" => "http://erp/in" }
      described_class.boot(env: env, logger: Logger.new(StringIO.new), connect: ->(_config) { client })
      expect(Fleet::Chargeback).to have_received(:start).with(env: env, feed: nil, logger: kind_of(Logger))
      expect(runner).to have_received(:stop)
    end

    it "gives the chargeback push the Postgres registry's feed only" do
      store = Fleet::Registry::ActiveRecordStore.allocate
      expect(described_class.chargeback_feed(store)).to be_a(Fleet::Registry::ActiveRecordStore::ChargebackFeed)
      expect(described_class.chargeback_feed(Fleet::Registry::MemoryStore.new)).to be_nil
    end

    it "gives SIEM export the Postgres registry's feed only" do
      store = Fleet::Registry::ActiveRecordStore.allocate
      expect(described_class.siem_feed(store)).to be_a(Fleet::Registry::ActiveRecordStore::SiemFeed)
      expect(described_class.siem_feed(Fleet::Registry::MemoryStore.new)).to be_nil
    end

    it "uses a real Temporal connection by default" do
      allow(Temporalio::Client).to receive(:connect).and_return(client)
      expect(described_class.default_connector.call(Fleet::Control::Config.new)).to be(client)
      expect(Temporalio::Client).to have_received(:connect).with("localhost:7233", "default", interceptors: [])
    end
  end
end

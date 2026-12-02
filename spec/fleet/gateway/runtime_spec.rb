# typed: false
# frozen_string_literal: true

require "rails_helper"
require "support/factories"

RSpec.describe Fleet::Gateway::Runtime do
  before { described_class.reset! }

  after { described_class.reset! }

  it "builds config from the environment and the store, limiter, and logger lazily" do
    allow(Temporalio::Client).to receive(:connect).and_return(instance_double(Temporalio::Client))
    expect(described_class.config).to be_a(Fleet::Gateway::Config)
    expect(described_class.store).to be_a(Fleet::Registry::ActiveRecordStore)
    expect(described_class.rate_limiter).to be_a(Fleet::Gateway::RateLimiter)
    expect(described_class.logger).to be_a(Logger)
    expect(described_class.auth).to be_a(Fleet::Gateway::Auth)
    expect(described_class.authority).to equal(described_class.authority)
    expect(described_class.ingress).to be_a(Fleet::Gateway::Ingress)
  end

  it "uses the registry-backed limiter when a database is configured" do
    described_class.config = Fleet::Gateway::Config.new(database_url: "postgres://db/fleet", rate_limit_per_minute: 3)
    described_class.store = Fleet::Registry::MemoryStore.new
    limiter = described_class.rate_limiter
    expect(limiter).to be_a(Fleet::Gateway::RegistryRateLimiter)
    expect(described_class.rate_limiter).to equal(limiter)
    expect(limiter.allow?("api")).to be(true)
  end

  it "connects the Temporal client on first use of the launcher" do
    described_class.config = Fleet::Gateway::Config.new(temporal_address: "t:7233", temporal_namespace: "ns",
                                                        task_queue: "q")
    client = instance_double(Temporalio::Client)
    allow(Temporalio::Client).to receive(:connect).with("t:7233", "ns", interceptors: []).and_return(client)
    launcher = described_class.launcher
    expect(launcher).to be_a(Fleet::Gateway::Launcher)
    expect(described_class.launcher).to equal(launcher)
    expect(Temporalio::Client).to have_received(:connect).once
  end

  it "posts the authority's approvals to Slack when a bot token is configured, else to the log" do
    described_class.store = Fleet::Registry::MemoryStore.new
    stub_const("ENV", ENV.to_h.merge("SLACK_BOT_TOKEN" => "xoxb-1", "SLACK_API_URL" => "http://slack.test/api"))
    sink = described_class.notifier.sink
    expect(sink).to be_a(Fleet::Control::Notifier::SlackSink)
    expect(sink.instance_variable_get(:@client).inspect).to include("base_url=http://slack.test/api")
    expect(described_class.authority.instance_variable_get(:@notifier)).to equal(described_class.notifier)

    described_class.reset!
    stub_const("ENV", ENV.to_h.except("SLACK_BOT_TOKEN"))
    expect(described_class.notifier.sink).to be_a(Fleet::Control::Notifier::LoggerSink)
    notifier = Fleet::Control::Notifier.new
    described_class.notifier = notifier
    expect(described_class.notifier).to equal(notifier)
  end

  it "signals an approval to the workflow a running run's row names, and nothing for other runs" do
    store = Fleet::Registry::MemoryStore.new
    described_class.store = store
    client = instance_double(Temporalio::Client, namespace: "default")
    handle = instance_double(Temporalio::Client::WorkflowHandle)
    allow(client).to receive(:workflow_handle).with("wf-1").and_return(handle)
    allow(handle).to receive(:signal)
    described_class.launcher = Fleet::Gateway::Launcher.new(client: client)
    store.create_run(Factories.run_record(run_id: "run_1", workflow_id: "wf-1"))
    store.create_run(Factories.run_record(run_id: "run_2", workflow_id: "wf-2", status: "succeeded"))
    payload = { "request_id" => "run_1:appa:x", "approved" => true, "approver" => "u1" }
    signal = described_class.authority.instance_variable_get(:@signal)
    expect(signal.call("run_1", payload)).to be(true)
    expect(handle).to have_received(:signal).with("approval", payload)
    expect([signal.call("run_2", payload), signal.call("run_x", payload)]).to eq([false, false])
  ensure
    described_class.reset!
  end

  it "accepts injected collaborators and drops them on reset!" do
    store = Fleet::Registry::MemoryStore.new
    described_class.store = store
    described_class.launcher = Fleet::Gateway::Launcher.new(client: instance_double(Temporalio::Client))
    expect(described_class.ingress).to be_a(Fleet::Gateway::Ingress)
    expect(described_class.store).to equal(store)
    described_class.reset!
    expect(described_class.store).not_to equal(store)
  end
end

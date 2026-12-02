# typed: false
# frozen_string_literal: true

require "json"
require "securerandom"
require "stringio"
require "yaml"
require "aws-sdk-sqs"
require "fleet/dev/seed"

RSpec.describe Fleet::Dev::Seed do
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:out) { StringIO.new }
  let(:queues) { [] }
  let(:project) { "spec-#{SecureRandom.hex(3)}" }

  define_method(:config) do |llm = "fake"|
    Fleet::Dev::Config.from_env({ "FLEET_DEV_PROJECT" => project, "FLEET_DEV_LLM" => llm }, root: root)
  end

  after { FileUtils.rm_rf(File.join(root, "tmp", "dev", project)) }

  it "creates the queue, reloads the fake LLM scenario and deploys both examples" do
    cfg = config
    script = stub_request(:put, "#{cfg.url('fake_llm')}/_fake/script")
             .with(body: JSON.generate(YAML.safe_load_file(File.join(root, "deploy/dev/fake_llm.yaml"))),
                   headers: { "Content-Type" => "application/json" })
             .to_return(status: 200)
    records = described_class.new(cfg, store: store, out: out, create_queue: ->(name) { queues << name }).run
    expect(queues).to eq([Fleet::Dev::Config::QUEUE])
    expect(script).to have_been_requested
    expect(records.map { |r| "#{r.team}/#{r.name}" }).to eq(%w[demo/hello payments/k8s-alert-triage])
    queue = records.first.triggers.find { |t| t["type"] == "queue" }
    expect(queue["queue"]).to eq(cfg.queue_url)
    hello = YAML.safe_load_file(File.join(cfg.agents_dir, "hello", "agent.yaml"))
    expect(hello.dig("spec", "triggers").map { |t| t["queue"] }).to eq([nil, cfg.queue_url])
    expect(out.string).to include("queue     #{cfg.queue_url}\n", "fake LLM  deploy/dev/fake_llm.yaml\n",
                                  "deployed  demo/hello sha256:", "deployed  payments/k8s-alert-triage sha256:")
  end

  it "stops when the fake LLM refuses the scenario, before deploying anything" do
    seed = described_class.new(config, store: store, out: out, create_queue: ->(_) {}, put: ->(_, _) { 400 })
    expect { seed.run }.to raise_error(Fleet::Dev::Error, %r{refused deploy/dev/fake_llm.yaml \(HTTP 400\)})
    expect(out.string).not_to include("deployed")
  end

  it "leaves the model alone with a real LLM and creates the queue on ElasticMQ by default" do
    client = instance_double(Aws::SQS::Client)
    allow(Aws::SQS::Client).to receive(:new).and_return(client)
    allow(client).to receive(:create_queue)
    calls = []
    cfg = config("real")
    records = described_class.new(cfg, store: store, out: out, put: ->(url, _) { calls << url }).run
    expect(records.size).to eq(2)
    expect(calls).to be_empty
    expect(Aws::SQS::Client).to have_received(:new)
      .with(hash_including(region: "us-east-1", endpoint: cfg.url("sqs")))
    expect(client).to have_received(:create_queue).with(queue_name: Fleet::Dev::Config::QUEUE)
    expect(out.string).not_to include("fake LLM")
  end
end

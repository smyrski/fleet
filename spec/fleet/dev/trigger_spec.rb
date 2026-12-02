# typed: false
# frozen_string_literal: true

require "json"
require "securerandom"
require "stringio"
require "aws-sdk-sqs"
require "fleet/dev/trigger"

RSpec.describe Fleet::Dev::Trigger do
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:config) { Fleet::Dev::Config.from_env({ "FLEET_DEV_PROJECT" => "spec-#{SecureRandom.hex(3)}" }, root: root) }
  let(:secrets) { Fleet::Dev::Secrets.from_hash({}) }
  let(:out) { StringIO.new }
  let(:posts) { [] }
  let(:sent) { [] }
  let(:response) { [202, JSON.generate("run_id" => "run-1")] }

  define_method(:trigger) do |**opts|
    post = lambda do |url, token, body|
      posts << [url, token, JSON.parse(body)]
      response
    end
    described_class.new(config, secrets, out: out, post: post, send_message: ->(q, b) { sent << [q, b] }, **opts)
  end

  define_method(:report_for) do |status, body|
    t = described_class.new(config, secrets, out: out, post: ->(*_) { [status, body] }, send_message: ->(*_) {})
    [t.run("hello", nil), out.string]
  end

  it "starts demo/hello through the API with the default or a given input and prints the run" do
    expect(trigger.run("hello", nil)).to eq(0)
    expect(trigger.run("hello", '{"name":"you"}')).to eq(0)
    url = "#{config.gateway_url}/api/runs"
    expect(posts).to eq([
                          [url, secrets.webhook("api"), { "team" => "demo", "agent" => "hello",
                                                          "input" => { "name" => "world" } }],
                          [url, secrets.webhook("api"), { "team" => "demo", "agent" => "hello",
                                                          "input" => { "name" => "you" } }]
                        ])
    expect(out.string).to include("HTTP 202 {\"run_id\":\"run-1\"}\nrun run-1: #{config.gateway_url}/ui/runs/run-1\n")
  end

  it "rejects a hello input that is not a JSON object or not JSON" do
    expect { trigger.run("hello", "[1]") }.to raise_error(Fleet::Dev::Error, /must be a JSON object/)
    expect { trigger.run("hello", "{") }.to raise_error(Fleet::Dev::Error, /not valid JSON/)
    expect(posts).to be_empty
  end

  it "posts the triage test alert with a fresh fingerprint each time" do
    2.times { trigger.run("alert", nil) }
    url, token, payload = posts.first
    expect(url).to eq("#{config.gateway_url}/webhooks/alertmanager/payments/k8s-alert-triage")
    expect(token).to eq(secrets.webhook("alertmanager"))
    expect(payload.fetch("alerts").map { |a| a["fingerprint"] }).to all(match(/\Adev-\h{12}\z/))
    expect(posts.map { |p| p[2]["alerts"][0]["fingerprint"] }.uniq.size).to eq(2)
  end

  it "sends an SQS message with a default or a given body" do
    expect(trigger.run("sqs", nil)).to eq(0)
    expect(trigger.run("sqs", '{"id":"7"}')).to eq(0)
    expect(sent.map(&:first)).to eq([config.queue_url] * 2)
    expect(JSON.parse(sent[0][1])).to include("name" => "queue", "id" => match(/\A\h{8}\z/))
    expect(sent[1][1]).to eq('{"id":"7"}')
    expect(out.string).to include("sent to #{config.queue_url}: {\"id\":\"7\"}", "#{config.gateway_url}/ui/runs")
    expect { trigger.run("sqs", "nope") }.to raise_error(Fleet::Dev::Error, /not valid JSON/)
  end

  it "explains its usage for an unknown kind" do
    expect { trigger.run("other", nil) }.to raise_error(Fleet::Dev::Error, %r{usage: bin/dev trigger hello})
    expect { trigger.run(nil, nil) }.to raise_error(Fleet::Dev::Error, /usage/)
  end

  it "lists every run id in a batch response and fails on a non-2xx status" do
    body = JSON.generate("results" => [{ "run_id" => "a" }, { "run_id" => 5 }, "x", { "run_id" => "b" }])
    code, text = report_for(200, body)
    expect(code).to eq(0)
    expect(text.scan(/^run (\w+):/).flatten).to eq(%w[a b])
    expect(report_for(500, "boom").first).to eq(1)
    expect(report_for(199, "[1]").first).to eq(1)
    expect(out.string).not_to include("run 5")
  end

  it "posts with a bearer token by default" do
    stub = stub_request(:post, "#{config.gateway_url}/api/runs")
           .with(headers: { "Authorization" => "Bearer #{secrets.webhook('api')}",
                            "Content-Type" => "application/json" })
           .to_return(status: 201, body: '{"run_id":"r9"}')
    t = described_class.new(config, secrets, out: out, send_message: ->(*_) {})
    expect(t.run("hello", nil)).to eq(0)
    expect(stub).to have_been_requested
    expect(out.string).to include("run r9:")
  end

  it "sends to ElasticMQ with dev credentials by default" do
    client = instance_double(Aws::SQS::Client)
    allow(Aws::SQS::Client).to receive(:new).and_return(client)
    allow(client).to receive(:send_message)
    described_class.new(config, secrets, out: out).run("sqs", '{"id":"1"}')
    expect(Aws::SQS::Client).to have_received(:new)
      .with(hash_including(region: "us-east-1", endpoint: config.url("sqs")))
    expect(client).to have_received(:send_message).with(queue_url: config.queue_url, message_body: '{"id":"1"}')
  end
end

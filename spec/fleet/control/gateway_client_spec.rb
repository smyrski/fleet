# typed: false
# frozen_string_literal: true

require "fleet/control/gateway_client"
require "fleet/gateway/auth"

RSpec.describe Fleet::Control::GatewayClient do
  subject(:client) { described_class.new(url: "http://gw.test:8080", secret: "db-secret") }

  let(:agent) { Fleet::Contracts::AgentRef.new(team: "payments", name: "retry-review") }
  let(:url) { "http://gw.test:8080/webhooks/database/payments/retry-review" }
  let(:event) { { "id" => "evt_db_1", "dedupe_key" => "db:0:1" } }

  it "signs the body the way the gateway verifies it" do
    body = JSON.generate(event)
    headers = { "X-Fleet-Signature" => Fleet::Gateway::Auth.sign(body, "db-secret"),
                "Content-Type" => "application/json" }
    stub = stub_request(:post, url).with(body: body, headers: headers)
                                   .to_return(status: 202, body: { run_id: "run_1" }.to_json)
    delivery = client.deliver(agent, event)
    expect([delivery.status, delivery.accepted?, delivery.body]).to eq([202, true, { "run_id" => "run_1" }])
    expect(stub).to have_been_requested
  end

  it "reports a deduplicated event as accepted and backpressure as not" do
    stub_request(:post, url).to_return({ status: 200, body: "{}" }, { status: 503, body: "[1]" },
                                       { status: 429, body: "not json" }, { status: 404, body: "" })
    expect(client.deliver(agent, event).accepted?).to be(true)
    expect([503, 429, 404].map { |_| client.deliver(agent, event) }.map { |d| [d.status, d.accepted?, d.body] })
      .to eq([[503, false, {}], [429, false, {}], [404, false, {}]])
  end

  it "posts queue messages to the queue path and tells a quota refusal and the final answers apart" do
    queue = described_class.new(url: "http://gw.test:8080", secret: "q",
                                path_prefix: described_class::QUEUE_PATH_PREFIX)
    stub_request(:post, "http://gw.test:8080/webhooks/queue/payments/retry-review")
      .to_return({ status: 503, body: { error: "quota_exceeded" }.to_json }, { status: 503, body: "{}" },
                 { status: 422, body: "{}" }, { status: 413, body: "{}" })
    deliveries = Array.new(4) { queue.deliver(agent, event) }
    expect(deliveries.map { |d| [d.status, d.accepted?, d.quota_exceeded?] })
      .to eq([[503, false, true], [503, false, false], [422, false, false], [413, false, false]])
  end

  it "raises on any other status" do
    stub_request(:post, url).to_return(status: 500, body: "boom")
    expect { client.deliver(agent, event) }
      .to raise_error(described_class::Error, "gateway returned HTTP 500 for payments/retry-review")
  end

  it "uses TLS for an https gateway" do
    tls = described_class.new(url: "https://gw.test", secret: "s")
    stub_request(:post, "https://gw.test/webhooks/database/payments/retry-review").to_return(status: 202, body: "{}")
    expect(tls.deliver(agent, event).status).to eq(202)
  end
end

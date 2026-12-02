# typed: false
# frozen_string_literal: true

require "fleet/gateway/alertmanager"
require "fleet/gateway/http_error"
require "support/factories"

RSpec.describe Fleet::Gateway::Alertmanager do
  let(:agent) { Factories.agent_ref }
  let(:now) { "2026-10-31T12:00:00Z" }
  let(:payload) do
    {
      "receiver" => "fleet", "status" => "firing", "groupKey" => "{}:{alertname=\"Down\"}",
      "groupLabels" => { "alertname" => "Down" }, "externalURL" => "http://am", "version" => "4",
      "alerts" => [
        { "status" => "firing", "labels" => { "alertname" => "Down", "severity" => "critical", "code" => 500 },
          "annotations" => { "summary" => "pod down" }, "fingerprint" => "3f9a" },
        { "status" => "resolved", "labels" => { "alertname" => "Slow", "severity" => "info" },
          "fingerprint" => "ab12" },
        { "status" => "firing", "labels" => { "alertname" => "NoFp", "severity" => "warning" } }
      ]
    }
  end

  it "produces one event per alert with labels, priority, dedupe key, and group payload" do
    events = described_class.events(payload, agent: agent, received_at: now)
    expect(events.size).to eq(3)
    first = events.first
    expect(first.id).to start_with("evt_")
    expect(first.source).to eq("alertmanager")
    expect(first.received_at).to eq(now)
    expect(first.agent).to eq(agent)
    expect(first.dedupe_key).to eq("alert:3f9a")
    expect(first.labels).to eq("alertname" => "Down", "severity" => "critical", "code" => "500")
    expect(first.priority).to eq("critical")
    expect(first.caller.to_h).to eq("type" => "service", "id" => "alertmanager")
    expect(first.payload.keys).to contain_exactly("receiver", "status", "groupKey", "groupLabels", "externalURL",
                                                  "alert")
    expect(first.payload["alert"]["annotations"]).to eq("summary" => "pod down")
  end

  it "maps severities to priorities and flags resolved alerts" do
    events = described_class.events(payload, agent: agent, received_at: now)
    expect(events.map(&:priority)).to eq(%w[critical low normal])
    expect(events.map { |e| described_class.resolved?(e) }).to eq([false, true, false])
  end

  it "falls back to a label hash when the fingerprint is missing or blank" do
    events = described_class.events(payload, agent: agent, received_at: now)
    expect(events.last.dedupe_key).to match(/\Aalert:[0-9a-f]{64}\z/)
    blank = described_class.events({ "alerts" => [{ "fingerprint" => "", "labels" => { "a" => "1" } }] },
                                   agent: agent, received_at: now)
    expect(blank.first.dedupe_key).to eq("alert:#{Digest::SHA256.hexdigest('{"a":"1"}')}")
  end

  it "tolerates alerts without labels" do
    events = described_class.events({ "alerts" => [{ "fingerprint" => "x" }] }, agent: agent, received_at: now)
    expect(events.first.labels).to eq({})
    expect(events.first.priority).to eq("normal")
  end

  it "rejects payloads without an alerts array or with non-object alerts" do
    expect { described_class.events({ "alerts" => "no" }, agent: agent, received_at: now) }
      .to raise_error(Fleet::Gateway::HttpError) { |e| expect(e.status).to eq(400) }
    expect { described_class.events({ "alerts" => [1] }, agent: agent, received_at: now) }
      .to raise_error(Fleet::Gateway::HttpError) { |e| expect(e.status).to eq(400) }
  end
end

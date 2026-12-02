# typed: false
# frozen_string_literal: true

require "fleet/gateway/grafana"
require "fleet/gateway/http_error"
require "support/factories"

RSpec.describe Fleet::Gateway::Grafana do
  let(:agent) { Factories.agent_ref }
  let(:now) { "2026-10-31T12:00:00Z" }
  # Shape of a Grafana unified alerting webhook contact point notification (version 1).
  let(:payload) do
    {
      "receiver" => "fleet", "status" => "firing", "orgId" => 1, "groupKey" => "{}/{}:{alertname=\"HighLatency\"}",
      "groupLabels" => { "alertname" => "HighLatency" }, "commonLabels" => { "team" => "payments" },
      "commonAnnotations" => {}, "externalURL" => "https://grafana.example/", "version" => "1",
      "truncatedAlerts" => 0, "title" => "[FIRING:1] HighLatency", "state" => "alerting", "message" => "m",
      "alerts" => [
        { "status" => "firing", "fingerprint" => "c6eadffa33fcdf37",
          "labels" => { "alertname" => "HighLatency", "severity" => "critical", "grafana_folder" => "payments" },
          "annotations" => { "summary" => "p99 above 2s" }, "startsAt" => "2026-10-31T11:59:00Z",
          "endsAt" => "0001-01-01T00:00:00Z", "generatorURL" => "https://grafana.example/alerting/grafana/x/view",
          "values" => { "B" => 2.4 }, "valueString" => "[ var='B' value=2.4 ]" },
        { "status" => "resolved", "fingerprint" => "0b1d", "labels" => { "alertname" => "Errors" } }
      ]
    }
  end

  it "produces one grafana event per alert with labels, priority, dedupe key, and notification fields" do
    events = described_class.events(payload, agent: agent, received_at: now)
    expect(events.size).to eq(2)
    first = events.first
    expect(first.source).to eq("grafana")
    expect(first.caller.to_h).to eq("type" => "service", "id" => "grafana")
    expect(first.dedupe_key).to eq("alert:c6eadffa33fcdf37")
    expect(first.labels).to eq("alertname" => "HighLatency", "severity" => "critical", "grafana_folder" => "payments")
    expect(first.priority).to eq("critical")
    expect(first.payload.keys).to contain_exactly("receiver", "status", "orgId", "groupKey", "groupLabels",
                                                  "commonLabels", "commonAnnotations", "externalURL",
                                                  "truncatedAlerts", "title", "state", "message", "alert")
    expect(first.payload["alert"]["valueString"]).to eq("[ var='B' value=2.4 ]")
  end

  it "flags resolved alerts the same way as Alertmanager" do
    events = described_class.events(payload, agent: agent, received_at: now)
    expect(events.map { |e| Fleet::Gateway::Alertmanager.resolved?(e) }).to eq([false, true])
  end

  it "rejects payloads without an alerts array" do
    expect { described_class.events({ "state" => "alerting" }, agent: agent, received_at: now) }
      .to raise_error(Fleet::Gateway::HttpError, "grafana payload must contain an alerts array")
  end
end

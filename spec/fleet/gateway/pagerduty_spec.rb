# typed: false
# frozen_string_literal: true

require "fleet/gateway/auth"
require "fleet/gateway/pagerduty"
require "support/factories"
require "support/pagerduty_fixtures"

RSpec.describe Fleet::Gateway::Pagerduty do
  let(:agent) { Factories.agent_ref }
  let(:now) { "2026-11-12T18:45:23Z" }

  define_method(:parse) do |name, **overrides|
    described_class.parse(PagerdutyFixtures.load(name, **overrides), agent: agent, received_at: now)
  end

  describe ".signed?" do
    let(:body) { '{"event":{"id":"01X"}}' }

    it "accepts any v1 value of the header that signs the raw body" do
      good = described_class.sign(body, "pd-secret")
      expect(good).to start_with("v1=")
      expect(described_class.signed?(good, body, "pd-secret")).to be(true)
      expect(described_class.signed?("v1=deadbeef, #{good}", body, "pd-secret")).to be(true)
      expect(described_class.signed?(good.upcase.sub("V1=", "v1="), body, "pd-secret")).to be(true)
    end

    it "rejects a wrong key, another body, another scheme, a missing header or a missing secret" do
      good = described_class.sign(body, "pd-secret")
      expect(described_class.signed?(described_class.sign(body, "other"), body, "pd-secret")).to be(false)
      expect(described_class.signed?(good, "#{body} ", "pd-secret")).to be(false)
      expect(described_class.signed?(good.sub("v1=", "v0="), body, "pd-secret")).to be(false)
      expect(described_class.signed?(nil, body, "pd-secret")).to be(false)
      expect(described_class.signed?(good, body, nil)).to be(false)
      expect(described_class.signed?(good, body, "")).to be(false)
    end

    it "is checked by Auth with the agent's own secret first, else the shared one" do
      own = Fleet::Gateway::Auth.new(secrets: { "pagerduty:#{agent}" => "own", "pagerduty" => "shared" })
      expect(own.pagerduty_signed?(agent, signature: described_class.sign(body, "own"), body: body)).to be(true)
      expect(own.pagerduty_signed?(agent, signature: described_class.sign(body, "shared"), body: body)).to be(false)
      shared = Fleet::Gateway::Auth.new(secrets: { "pagerduty" => "shared" })
      expect(shared.pagerduty_signed?(agent, signature: described_class.sign(body, "shared"), body: body)).to be(true)
      none = Fleet::Gateway::Auth.new(secrets: { "alertmanager" => "shared" })
      expect(none.pagerduty_signed?(agent, signature: described_class.sign(body, "shared"), body: body)).to be(false)
    end
  end

  describe ".parse" do
    it "maps a triggered incident into a critical event keyed by the incident" do
      delivery = parse("incident_triggered")
      expect(delivery).to have_attributes(event_type: "incident.triggered", incident: true)
      event = delivery.event
      expect(event).to have_attributes(source: "pagerduty", received_at: now, agent: agent, priority: "critical",
                                       dedupe_key: "pagerduty:Q2HSEC0VK4XUN2")
      expect(event.id).to match(/\Aevt_pd_\h{32}\z/)
      expect(event.caller.to_h).to eq("type" => "service", "id" => "pagerduty")
      expect(event.labels).to eq("event_type" => "incident.triggered", "incident_id" => "Q2HSEC0VK4XUN2",
                                 "service_id" => "PF9KMXH", "service" => "Payments API", "urgency" => "high",
                                 "status" => "triggered")
      expect(event.payload.keys).to eq(%w[event incident])
      expect(event.payload["event"]).to eq(
        "id" => "01DEN2HSI2AIOO2V2Q7TVTGF2O", "event_type" => "incident.triggered", "resource_type" => "incident",
        "occurred_at" => "2026-11-12T18:45:22.169Z", "agent" => { "id" => "PF9KMXH", "name" => "Payments API" },
        "client" => { "name" => "Prometheus", "url" => "https://prometheus.acme.example/graph" }
      )
      expect(event.payload["incident"]).to eq(
        "id" => "Q2HSEC0VK4XUN2", "number" => 4211, "title" => "payments-api: 5xx rate above 5% for 10m",
        "status" => "triggered", "urgency" => "high",
        "html_url" => "https://acme.pagerduty.com/incidents/Q2HSEC0VK4XUN2",
        "incident_key" => "d3640fbd41094207a1c11e58e46b1662", "created_at" => "2026-11-12T18:45:21Z",
        "service" => { "id" => "PF9KMXH", "name" => "Payments API" },
        "escalation_policy" => { "id" => "PUS0KTE", "name" => "Payments Primary" },
        "assignees" => [{ "id" => "PTUXL6G", "name" => "Dana Oncall" }],
        "teams" => [{ "id" => "PFCVPS0", "name" => "Payments" }], "priority" => "P1",
        "body_details" => "5xx ratio 7.2% on payments-api (namespace payments) since 18:35 UTC"
      )
    end

    it "derives a stable event id from the agent and PagerDuty's event id" do
      first = parse("incident_triggered").event
      expect(parse("incident_triggered").event.id).to eq(first.id)
      other = described_class.parse(PagerdutyFixtures.load("incident_triggered"),
                                    agent: Factories.agent_ref(name: "other"), received_at: now).event
      expect(other.id).not_to eq(first.id)
      expect(parse("incident_triggered", event: { "id" => "01NEW" }).event.id).not_to eq(first.id)
    end

    it "maps low urgency, no priority and no assignees to a normal event with fewer fields" do
      event = parse("incident_triggered", data: { "urgency" => "low", "priority" => nil, "assignees" => [],
                                                  "body" => nil, "teams" => "bogus" }).event
      expect(event.priority).to eq("normal")
      expect(event.payload["incident"].keys).not_to include("priority", "assignees", "teams", "body_details")
    end

    it "keeps a note's content and maps its incident reference" do
      event = parse("incident_annotated").event
      expect(event.dedupe_key).to eq("pagerduty:Q2HSEC0VK4XUN2")
      expect(event.priority).to eq("normal")
      expect(event.payload["incident"]).to eq("id" => "Q2HSEC0VK4XUN2",
                                              "title" => "payments-api: 5xx rate above 5% for 10m",
                                              "html_url" => "https://acme.pagerduty.com/incidents/Q2HSEC0VK4XUN2")
      expect(event.payload["data"]).to include("type" => "incident_note",
                                               "content" => start_with("Rolled back payments-api"))
      expect(event.payload["event"]).not_to have_key("client")
      expect(event.labels).to eq("event_type" => "incident.annotated", "incident_id" => "Q2HSEC0VK4XUN2")
    end

    it "keys an event about another resource by its type and id, or the event id" do
      delivery = parse("service_updated")
      expect(delivery.incident).to be(false)
      expect(delivery.event.dedupe_key).to eq("pagerduty:service:PF9KMXH")
      expect(delivery.event.payload["incident"]).to eq({})
      bare = described_class.parse({ "event" => { "id" => "01E", "event_type" => "service.deleted",
                                                  "data" => "gone" } }, agent: agent, received_at: now)
      expect(bare.event.dedupe_key).to eq("pagerduty:unknown:01E")
      expect(bare.event.payload["data"]).to eq({})
    end

    it "answers a ping with no event" do
      delivery = parse("pagey_ping")
      expect(delivery).to have_attributes(event_type: "pagey.ping", event: nil, incident: false)
    end

    it "rejects a delivery without an event object, id or event type" do
      [{}, { "event" => [] }, { "event" => { "id" => "", "event_type" => "incident.triggered" } },
       { "event" => { "id" => "01E" } }].each do |payload|
        expect { described_class.parse(payload, agent: agent, received_at: now) }
          .to raise_error(Fleet::Gateway::HttpError) { |e| expect(e.status).to eq(400) }
      end
    end
  end
end

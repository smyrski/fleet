# typed: false
# frozen_string_literal: true

require "fleet/gateway"
require "support/factories"
require "support/pagerduty_fixtures"

RSpec.describe Fleet::Gateway::PagerdutyIngress do
  subject(:router) { described_class.new(ingress) }

  let(:ingress) { instance_double(Fleet::Gateway::Ingress) }
  let(:agent) { Factories.agent_ref }
  let(:triggers) { [{ "type" => "api" }, { "type" => "pagerduty" }] }
  let(:ok) { Fleet::Gateway::Outcome.new(status: 200, body: {}) }

  before do
    version = instance_double(Fleet::Registry::AgentVersionRecord, triggers: triggers)
    allow(ingress).to receive_messages(agent_version: version, accept: ok, signal_update: ok, ignore: ok)
  end

  define_method(:deliver) do |name, **overrides|
    router.deliver(PagerdutyFixtures.load(name, **overrides), agent: agent, received_at: "2026-11-12T18:45:23Z")
  end

  it "answers a ping without looking up the agent" do
    outcome = deliver("pagey_ping")
    expect([outcome.status, outcome.body]).to eq([200, { "ping" => true, "event_type" => "pagey.ping" }])
    expect(ingress).not_to have_received(:agent_version)
  end

  it "starts a run for a triggered incident under the matching trigger's index" do
    expect(deliver("incident_triggered")).to be(ok)
    expect(ingress).to have_received(:accept)
      .with(having_attributes(dedupe_key: "pagerduty:Q2HSEC0VK4XUN2"), trigger_index: 1)
  end

  it "signals follow-up incident events to the open run" do
    %w[incident_acknowledged incident_resolved incident_annotated].each { |name| deliver(name) }
    expect(ingress).to have_received(:signal_update).exactly(3).times
    expect(ingress).not_to have_received(:accept)
  end

  context "with filters" do
    let(:triggers) do
      [{ "type" => "pagerduty", "services" => ["Checkout"], "event_types" => %w[incident.triggered] },
       { "type" => "pagerduty", "services" => ["PF9KMXH"], "urgencies" => ["low"],
         "event_types" => %w[incident.triggered incident.reopened] },
       { "type" => "pagerduty", "urgencies" => ["high"], "event_types" => ["incident.escalated"] }]
    end

    it "ignores a start event no trigger's filters match, with the first trigger's reason" do
      deliver("incident_triggered")
      expect(ingress).to have_received(:ignore)
        .with(having_attributes(dedupe_key: "pagerduty:Q2HSEC0VK4XUN2"), "service Payments API is not in services")
    end

    it "starts under a later trigger whose filters match, and signals event types no trigger starts on" do
      deliver("incident_triggered", data: { "urgency" => "low" })
      expect(ingress).to have_received(:accept).with(anything, trigger_index: 1)
      deliver("incident_triggered", event: { "event_type" => "incident.escalated" })
      expect(ingress).to have_received(:accept).with(anything, trigger_index: 2)
      deliver("incident_acknowledged")
      expect(ingress).to have_received(:signal_update).once
    end
  end

  it "ignores events about other resources" do
    deliver("service_updated")
    expect(ingress).to have_received(:ignore).with(anything, "service.updated is not an incident event")
  end

  context "without a pagerduty trigger" do
    let(:triggers) { [{ "type" => "api" }] }

    it "ignores every event" do
      deliver("incident_triggered")
      expect(ingress).to have_received(:ignore).with(anything, "agent has no pagerduty trigger")
    end
  end
end

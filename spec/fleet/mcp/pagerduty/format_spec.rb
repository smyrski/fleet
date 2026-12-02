# typed: false
# frozen_string_literal: true

require "fleet"
require "support/pagerduty_api"

RSpec.describe Fleet::MCP::Pagerduty::Format do
  it "renders an incident as one compact row, and its state without free text" do
    incident = PagerdutyApi.incident
    expect(described_class.incident_row(incident))
      .to eq("Q2HSEC0VK4XUN2 #4211 [triggered high P1] Payments API (PF9KMXH) created 2026-11-12T18:45:21Z " \
             "assigned Dana Oncall: payments-api: 5xx rate above 5% for 10m")
    expect(described_class.incident_state(incident))
      .to eq("incident Q2HSEC0VK4XUN2 (#4211) is triggered, escalation level 1, assigned PTUXL6G")
    bare = { "id" => "Q1", "number" => 1, "status" => "resolved", "title" => "x" * 300, "assignments" => ["junk"] }
    expect(described_class.incident_row(bare)).to eq("Q1 #1 [resolved] - created : #{'x' * 157}...")
    expect(described_class.incident_state(bare))
      .to eq("incident Q1 (#1) is resolved, escalation level ?, assigned nobody")
  end

  it "renders an incident's header with its escalation, key, last change and details" do
    lines = described_class.incident_detail(PagerdutyApi.incident)
    expect(lines.drop(1)).to eq(
      ["url: https://acme.pagerduty.com/incidents/Q2HSEC0VK4XUN2",
       "escalation: Payments Primary (PUS0KTE) level 1",
       "incident_key: d3640fbd41094207a1c11e58e46b1662",
       "last change: 2026-11-12T18:45:21Z by Payments API (PF9KMXH)",
       "details: 5xx ratio 7.2% on payments-api since 18:35 UTC"]
    )
    structured = described_class.incident_detail({ "id" => "Q1", "body" => { "details" => { "a" => 1 } } })
    expect(structured.last).to eq('details: {"a":1}')
    expect(described_class.incident_detail({ "id" => "Q1" }).size).to eq(4)
  end

  it "renders alerts, timeline entries, notes and on-calls" do
    expect(described_class.alert_row(PagerdutyApi.alert))
      .to eq("PALERT1 [triggered critical] 2026-11-12T18:45:20Z HighErrorRate payments-api")
    expect(described_class.log_entry_row(PagerdutyApi.log_entry))
      .to eq("2026-11-12T18:45:21Z trigger by Prometheus: Triggered through the API.")
    expect(described_class.log_entry_row(PagerdutyApi.log_entry(type: "annotate_log_entry", agent: nil,
                                                                summary: "Note\n added")))
      .to eq("2026-11-12T18:45:21Z annotate: Note added")
    expect(described_class.note_row(PagerdutyApi.note))
      .to eq("2026-11-12T18:50:00Z Dana Oncall: Looking at the payments-api deploy.")
    expect(described_class.oncall_row(PagerdutyApi.oncall(level: 1, user: PagerdutyApi::DANA)))
      .to eq("level 1: Dana Oncall (PTUXL6G) via Payments Primary Rotation (PSCHED1) until 2026-11-13T09:00:00Z")
    expect(described_class.oncall_row(PagerdutyApi.oncall(level: 2, user: PagerdutyApi::LEE, schedule: nil, ends: nil)))
      .to eq("level 2: Lee Secondary (PLEE001) permanent")
  end

  it "renders services with integrations and change events with links and details" do
    expect(described_class.service_row(PagerdutyApi.service))
      .to eq("PF9KMXH Payments API [critical] escalation Payments Primary (PUS0KTE) " \
             "integrations: Prometheus (events_api_v2_inbound_integration)")
    expect(described_class.service_row({ "id" => "P1", "summary" => "Bare", "integrations" => ["x"] }))
      .to eq("P1 Bare [] escalation -")
    expect(described_class.change_event_row(PagerdutyApi.change_event))
      .to eq("2026-11-12T18:30:00Z [PF9KMXH] source argo-cd: Deploy payments-api v1.42.0 " \
             'links https://github.example/acme/payments/pull/812 details {"version":"1.42.0","author":"kim"}')
    expect(described_class.change_event_row({ "timestamp" => "t", "summary" => "s", "custom_details" => {} }))
      .to eq("t []: s")
  end

  it "names a reference by summary or name and id, or by id alone" do
    expect(described_class.ref({ "id" => "P1", "name" => "N" })).to eq("N (P1)")
    expect(described_class.ref({ "id" => "P1" })).to eq("P1")
    expect(described_class.ref("P1")).to eq("-")
  end
end

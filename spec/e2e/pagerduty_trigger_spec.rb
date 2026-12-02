# typed: false
# frozen_string_literal: true

# PagerDuty v3 webhooks as a trigger source (design §7.6, ADR-0011 §5), through the real
# gateway, Postgres, Temporal and workers: a signed incident.triggered starts a run with the
# incident in its input, keyed by the incident; a redelivery of the same event starts
# nothing; acknowledged and resolved events reach the running workflow as trigger_update;
# the trigger's service filter ignores other services with a recorded reason; and high
# urgency is critical, so it starts on a spent platform cap where low urgency is refused.
RSpec.describe "PagerDuty trigger end to end", :e2e do
  let(:agent) { Fleet::Contracts::AgentRef.new(team: "e2e", name: "e2e-pagerduty") }
  let(:incident_id) { "Q#{SecureRandom.hex(6).upcase}" }
  let(:workflow_id) { "agent:e2e/e2e-pagerduty:pagerduty:#{incident_id}" }

  before do
    deploy_agent("e2e-pagerduty")
    fake_llm.load("pagerduty")
  end

  define_method(:deliver) do |name, secret: nil, **options|
    gateway.pagerduty("e2e", "e2e-pagerduty", pagerduty_payload(name, incident_id: incident_id, **options),
                      secret: secret)
  end

  it "runs the agent on a signed incident.triggered and starts nothing for a redelivery" do
    event_id = "01#{SecureRandom.hex(12).upcase}"
    reply = deliver("incident_triggered", event_id: event_id)
    expect(reply.status).to eq(202)
    expect(reply.body).to include("started" => true, "workflow_id" => workflow_id)
    run_id = reply.body.fetch("run_id")

    expect(wait_for_workflow(workflow_id)).to include("status" => "succeeded",
                                                      "summary" => "Triaged the PagerDuty incident. " \
                                                                   "Nothing else to report.")
    run = wait_for_run(run_id)
    expect(run.status).to eq("succeeded")
    first = transcript(run_id)[1].content
    expect(first).to include("Trigger source: pagerduty", "caller service:pagerduty", incident_id,
                             '"number": 4211', '"title": "payments-api: 5xx rate above 5% for 10m"',
                             '"urgency": "high"', '"priority": "P1"', '"name": "Dana Oncall"',
                             '"html_url": "https://acme.pagerduty.com/incidents/Q2HSEC0VK4XUN2"',
                             '"body_details": "5xx ratio 7.2%')
    accepted = audit_events(run_id).find { |e| e.kind == "trigger_accepted" }
    expect(accepted.detail).to include("priority" => "critical", "source" => "pagerduty",
                                       "dedupe_key" => "pagerduty:#{incident_id}")

    # PagerDuty retries with the same event id: the receipt answers with the finished run.
    again = deliver("incident_triggered", event_id: event_id)
    expect(again.status).to eq(200)
    expect(again.body).to include("run_id" => run_id, "duplicate" => true)
    expect(Registry::Run.where(workflow_id: workflow_id).count).to eq(1)
    expect(fake_llm.requests.size).to eq(1)
  end

  it "refuses a bad signature with 401 and starts no run" do
    reply = deliver("incident_triggered", secret: "not-the-subscription-secret")
    expect(reply.status).to eq(401)
    expect(reply.body).to eq("error" => "unauthorized")
    shared = deliver("incident_triggered", secret: E2E::Stack::WEBHOOK_SECRETS.fetch("pagerduty"))
    expect(shared.status).to eq(401) # the agent has its own subscription secret
    expect(trigger_events(dedupe_key: "pagerduty:#{incident_id}")).to eq([])
    expect(Registry::Run.where(workflow_id: workflow_id).count).to eq(0)
  end

  it "answers PagerDuty's ping without a run" do
    reply = gateway.pagerduty("e2e", "e2e-pagerduty", pagerduty_payload("pagey_ping", incident_id: incident_id))
    expect([reply.status, reply.body]).to eq([200, { "ping" => true, "event_type" => "pagey.ping" }])
  end

  it "ignores an incident on another service with the reason recorded" do
    other = { "id" => "PSEARCH", "summary" => "Search", "type" => "service_reference" }
    reply = deliver("incident_triggered", service: other)
    expect(reply.status).to eq(200)
    expect(reply.body).to include("ignored" => true, "reason" => "service Search is not in services")
    events = trigger_events(dedupe_key: "pagerduty:#{incident_id}")
    expect(events.map { |e| [e.accepted, e.reason] }).to eq([[false, "service Search is not in services"]])
    expect(Registry::Run.where(workflow_id: workflow_id).count).to eq(0)
  end

  it "signals acknowledged and resolved events to the running workflow, which the agent reads" do
    reply = deliver("incident_triggered", title: "HOLD-PD payments-api: 5xx rate above 5% for 10m")
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")
    fake_llm.wait_for_requests(1) # turn 1 is now held at the pd-first-turn gate

    acked = deliver("incident_acknowledged")
    resolved = deliver("incident_resolved")
    [acked, resolved].each do |r|
      expect(r.status).to eq(200)
      expect(r.body).to include("signaled" => true, "workflow_id" => workflow_id)
    end
    fake_llm.open_gate("pd-first-turn")

    expect(wait_for_workflow(workflow_id)).to include(
      "status" => "succeeded",
      "summary" => "Incident acknowledged by Dana Oncall and resolved while I was checking; closing out."
    )
    expect(wait_for_run(run_id).status).to eq("succeeded")
    notes = transcript(run_id).select { |m| m.role == "user" }.map(&:content)
    expect(notes.join("\n")).to include(
      "PagerDuty update on the triggering incident: incident.acknowledged by Dana Oncall.",
      "The triggering PagerDuty incident has resolved. Finish once nothing is left to report.",
      '"event_type":"incident.resolved"'
    )
    expect(fake_llm.requests.pluck("response_index")).to eq([1, 0])
    signals = trigger_events(dedupe_key: "pagerduty:#{incident_id}").reject(&:run_id)
    expect(signals.map(&:reason)).to eq(["signaled trigger_update"] * 2)
  end

  describe "on a spent platform daily cap" do
    let(:cap) { E2E::Stack::PLATFORM_DAILY_USD * 1_000_000 }
    let(:filler) { "e2e-pd-platform-fill-#{SecureRandom.hex(6)}" }

    # Fills the ledger to half a dollar under the cap for another agent, as
    # spec/e2e/quotas_spec.rb does, and releases it after the example.
    before do
      now = Time.now.utc.iso8601
      used = store.quota_usage(agent: agent, now: now).platform_daily_usd_micros
      filled = store.reserve_quota(agent: Fleet::Contracts::AgentRef.new(team: "e2e", name: "platform-filler"),
                                   run_id: filler, amount_usd_micros: cap - used - 500_000, daily_cap_micros: nil,
                                   monthly_cap_micros: nil, now: now)
      raise "could not fill the platform cap: #{filled.reason}" unless filled.ok
    end

    after { store.settle_quota(run_id: filler, actual_usd_micros: 0) }

    it "refuses a low-urgency incident but starts a high-urgency one as critical" do
      low = deliver("incident_triggered", urgency: "low")
      expect(low.status).to eq(503)
      expect(low.body).to include("error" => "quota_exceeded",
                                  "reason" => start_with("platform daily cap $10000.000000 exceeded"))
      expect(trigger_events(dedupe_key: "pagerduty:#{incident_id}").map(&:accepted)).to eq([false])

      high = deliver("incident_triggered", urgency: "high")
      expect(high.status).to eq(202)
      run_id = high.body.fetch("run_id")
      expect(audit_events(run_id).find { |e| e.kind == "trigger_accepted" }.detail)
        .to include("priority" => "critical")
      expect(store.quota_usage(agent: agent, now: Time.now.utc.iso8601).platform_daily_usd_micros).to be > cap
      expect(wait_for_workflow(workflow_id)["status"]).to eq("succeeded")
    end
  end
end

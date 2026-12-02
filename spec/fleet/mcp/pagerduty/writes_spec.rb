# typed: false
# frozen_string_literal: true

require "fleet"
require "support/pagerduty_api"

RSpec.describe Fleet::MCP::Pagerduty::Writes do
  let(:api) { "https://pd.test" }
  let(:client) { Fleet::MCP::Pagerduty::Client.new(token: "rw", api: api, from: "bot@acme.example") }
  let(:scope) { Fleet::MCP::Pagerduty::Scope.new(services: ["PF9KMXH"]) }
  let(:writes) { described_class.new(client: client, scope: scope, run_id: "run_1", call_id: "toolu_1") }
  let(:refused) { Fleet::MCP::RunContext::Refused }
  let(:error) { Fleet::MCP::Pagerduty::Operations::Error }
  let(:json) { { "Content-Type" => "application/json" } }
  let(:marker) { "(added by fleet run run_1, tool call toolu_1)" }

  define_method(:incident) do |**fields|
    stub_request(:get, "#{api}/incidents/Q1")
      .to_return(status: 200, body: { incident: PagerdutyApi.incident(id: "Q1", **fields) }.to_json, headers: json)
  end
  define_method(:update) do |change, answer = PagerdutyApi.incident(id: "Q1").merge(change)|
    stub_request(:put, "#{api}/incidents/Q1")
      .with(body: { incident: { type: "incident_reference" }.merge(change) }.to_json,
            headers: { "From" => "bot@acme.example" })
      .to_return(status: 200, body: { incident: answer }.to_json, headers: json)
  end
  define_method(:none_put) { expect(a_request(:put, /pd.test/)).not_to have_been_made }

  describe "#add_note" do
    it "posts the note with the run's provenance line" do
      incident
      stub_request(:get, "#{api}/incidents/Q1/notes").to_return(status: 200, body: { notes: [] }.to_json)
      post = stub_request(:post, "#{api}/incidents/Q1/notes")
             .with(body: { note: { content: "Rolled back v1.42.\n\n#{marker}" } }.to_json)
             .to_return(status: 201, body: { note: { id: "PNEW" } }.to_json)
      expect(writes.add_note(incident_id: "Q1",
                             content: " Rolled back v1.42. ")).to eq("added note PNEW to incident Q1")
      expect(post).to have_been_requested
      stub_request(:post, "#{api}/incidents/Q1/notes").to_return(status: 201, body: {}.to_json)
      expect(writes.add_note(incident_id: "Q1", content: "again")).to eq("added note ? to incident Q1")
    end

    it "returns the note this call already added instead of posting it twice" do
      incident
      notes = [PagerdutyApi.note, "junk", PagerdutyApi.note(id: "PMINE", content: "Rolled back.\n\n#{marker}")]
      stub_request(:get, "#{api}/incidents/Q1/notes").to_return(status: 200, body: { notes: notes }.to_json)
      expect(writes.add_note(incident_id: "Q1", content: "Rolled back."))
        .to eq("note PMINE was already added to incident Q1 by this call")
      expect(a_request(:post, /pd.test/)).not_to have_been_made
    end

    it "refuses empty or long content, an unpinned incident, and a call without an id" do
      expect { writes.add_note(incident_id: "Q1", content: " ") }.to raise_error(error, /content is empty/)
      expect { writes.add_note(incident_id: "Q1", content: "x" * 4001) }.to raise_error(error, /over 4000/)
      incident(service: PagerdutyApi::SEARCH)
      expect { writes.add_note(incident_id: "Q1", content: "x") }.to raise_error(refused)
      incident
      stub_request(:get, "#{api}/incidents/Q1/notes").to_return(status: 200, body: {}.to_json)
      anonymous = described_class.new(client: client, scope: scope, run_id: "run_1", call_id: nil)
      expect { anonymous.add_note(incident_id: "Q1", content: "x") }
        .to raise_error(refused, /add_note needs the tool call id \(X-Fleet-Tool-Call\)/)
    end
  end

  describe "#acknowledge" do
    it "acknowledges a triggered incident and leaves an acknowledged or resolved one alone" do
      incident
      put = update({ "status" => "acknowledged" })
      expect(writes.acknowledge(incident_id: "Q1"))
        .to eq("acknowledged; incident Q1 (#4211) is acknowledged, escalation level 1, assigned PTUXL6G")
      expect(put).to have_been_requested.once
      incident(status: "acknowledged")
      expect(writes.acknowledge(incident_id: "Q1")).to start_with("already acknowledged; incident Q1 (#4211)")
      incident(status: "resolved")
      expect(writes.acknowledge(incident_id: "Q1")).to start_with("not acknowledged: incident Q1 (#4211) is resolved")
      expect(put).to have_been_requested.once
    end
  end

  describe "#resolve" do
    it "resolves with a resolution, without one, and leaves a resolved incident alone" do
      incident
      with = update({ "status" => "resolved", "resolution" => "Rolled back." })
      expect(writes.resolve(incident_id: "Q1", resolution: "Rolled back.")).to start_with("resolved; incident Q1")
      plain = update({ "status" => "resolved" }, nil)
      expect(writes.resolve(incident_id: "Q1", resolution: "")).to include("is resolved") # the incident, merged
      expect([with, plain]).to all(have_been_requested.once)
      incident(status: "resolved")
      expect(writes.resolve(incident_id: "Q1")).to start_with("already resolved;")
    end
  end

  describe "#reassign" do
    it "assigns users, unless the incident already has exactly them" do
      incident
      put = update({ "assignments" => [{ "assignee" => { "id" => "PLEE001", "type" => "user_reference" } }] },
                   PagerdutyApi.incident(id: "Q1", assignees: [PagerdutyApi::LEE]))
      expect(writes.reassign(incident_id: "Q1", user_ids: ["PLEE001"])).to end_with("assigned PLEE001")
      expect(writes.reassign(incident_id: "Q1", user_ids: ["PTUXL6G"])).to start_with("already assigned;")
      expect(put).to have_been_requested.once
    end

    it "assigns an escalation policy in scope, unless the incident is already on it" do
      incident
      stub_request(:get, "#{api}/services/PF9KMXH")
        .to_return(status: 200, body: { service: PagerdutyApi.service(policy: %w[PSECOND Second]) }.to_json)
      put = update({ "escalation_policy" => { "id" => "PSECOND", "type" => "escalation_policy_reference" } })
      expect(writes.reassign(incident_id: "Q1", escalation_policy_id: "PSECOND"))
        .to start_with("reassigned to escalation policy PSECOND;")
      incident(policy: %w[PSECOND Second])
      expect(writes.reassign(incident_id: "Q1", escalation_policy_id: "PSECOND")).to start_with("already on escalation")
      expect { writes.reassign(incident_id: "Q1", escalation_policy_id: "POTHER") }.to raise_error(refused)
      expect(put).to have_been_requested.once
    end

    it "needs exactly one of users and an escalation policy" do
      expect { writes.reassign(incident_id: "Q1") }.to raise_error(error, /one of them/)
      expect { writes.reassign(incident_id: "Q1", user_ids: ["P1"], escalation_policy_id: "E1") }
        .to raise_error(error, /one of them/)
      expect { writes.reassign(incident_id: "Q1", user_ids: ["bad id"]) }.to raise_error(error, /user id/)
      none_put
    end
  end

  describe "#escalate" do
    it "sets an absolute level, not again when already there, and never on a resolved incident" do
      incident
      put = update({ "escalation_level" => 2 })
      expect(writes.escalate(incident_id: "Q1", escalation_level: 2)).to start_with("escalated;")
      expect(writes.escalate(incident_id: "Q1", escalation_level: 1)).to start_with("already at level 1;")
      incident(status: "resolved")
      expect { writes.escalate(incident_id: "Q1", escalation_level: 2) }.to raise_error(error, /is resolved/)
      expect(put).to have_been_requested.once
    end
  end

  describe "#create_incident" do
    let(:key) { "fleet-run_1-toolu_1" }
    let(:lookup) { { "incident_key" => key, "date_range" => "all" } }

    it "opens the incident with the call's dedup key and every field" do
      stub_request(:get, "#{api}/incidents").with(query: lookup).to_return(status: 200, body: { incidents: [] }.to_json)
      stub_request(:get, "#{api}/services/PF9KMXH").to_return(status: 200,
                                                              body: { service: PagerdutyApi.service }.to_json)
      body = { incident: { type: "incident", title: "payments down", incident_key: key,
                           service: { id: "PF9KMXH", type: "service_reference" }, urgency: "high",
                           body: { type: "incident_body", details: "5xx" },
                           escalation_policy: { id: "PUS0KTE", type: "escalation_policy_reference" } } }
      created = { incident: PagerdutyApi.incident(id: "QNEW") }
      post = stub_request(:post, "#{api}/incidents").with(body: body.to_json, headers: { "From" => "bot@acme.example" })
                                                    .to_return(status: 201, body: created.to_json)
      expect(writes.create_incident(service_id: "PF9KMXH", title: " payments down ", urgency: "high", details: "5xx",
                                    escalation_policy_id: "PUS0KTE")).to start_with("created; incident QNEW (#4211)")
      expect(post).to have_been_requested
      stub_request(:post, "#{api}/incidents").to_return(status: 201, body: {}.to_json)
      expect(writes.create_incident(service_id: "PF9KMXH", title: "t")).to start_with("created; incident  (#)")
    end

    it "returns the incident a repeat of the call already opened, found first or on PagerDuty's dedup rejection" do
      held = PagerdutyApi.incident(id: "QHELD", key: key)
      stub_request(:get, "#{api}/incidents").with(query: lookup)
                                            .to_return(status: 200, body: { incidents: [PagerdutyApi.incident,
                                                                                        held] }.to_json)
      expect(writes.create_incident(service_id: "PF9KMXH", title: "t"))
        .to start_with("already created by this call; incident QHELD")
      stub_request(:get, "#{api}/incidents").with(query: lookup)
                                            .to_return({ status: 200, body: { incidents: [] }.to_json },
                                                       { status: 200, body: { incidents: [held] }.to_json })
      stub_request(:post, "#{api}/incidents").to_return(status: 400, body: { error: { message: "dedup" } }.to_json)
      expect(writes.create_incident(service_id: "PF9KMXH", title: "t"))
        .to start_with("already created by this call; incident QHELD")
    end

    it "raises other failures, and refuses an unpinned service, a bad urgency or policy, and no title" do
      stub_request(:get, "#{api}/incidents").with(query: lookup).to_return(status: 200, body: { incidents: [] }.to_json)
      stub_request(:post, "#{api}/incidents").to_return(status: 400, body: { error: { message: "bad" } }.to_json)
      expect { writes.create_incident(service_id: "PF9KMXH", title: "t") }.to raise_error(Fleet::MCP::Pagerduty::Client::Error)
      stub_request(:post, "#{api}/incidents").to_return(status: 500, body: "")
      expect { writes.create_incident(service_id: "PF9KMXH", title: "t") }.to raise_error(/HTTP 500/)
      expect { writes.create_incident(service_id: "PSEARCH", title: "t") }.to raise_error(refused)
      expect { writes.create_incident(service_id: "PF9KMXH", title: " ") }.to raise_error(error, /title is empty/)
      expect do
        writes.create_incident(service_id: "PF9KMXH", title: "t", urgency: "p1")
      end.to raise_error(error, /urgency/)
      stub_request(:get, "#{api}/services/PF9KMXH").to_return(status: 200,
                                                              body: { service: PagerdutyApi.service }.to_json)
      expect { writes.create_incident(service_id: "PF9KMXH", title: "t", escalation_policy_id: "POTHER") }
        .to raise_error(refused)
    end
  end
end

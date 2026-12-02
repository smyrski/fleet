# typed: false
# frozen_string_literal: true

require "fleet"
require "support/pagerduty_api"

RSpec.describe Fleet::MCP::Pagerduty::Reads do
  let(:api) { "https://pd.test" }
  let(:client) { Fleet::MCP::Pagerduty::Client.new(token: "ro", api: api) }
  let(:pinned) { Fleet::MCP::Pagerduty::Scope.new(services: ["PF9KMXH"]) }
  let(:open) { Fleet::MCP::Pagerduty::Scope.new }
  let(:refused) { Fleet::MCP::RunContext::Refused }
  let(:error) { Fleet::MCP::Pagerduty::Operations::Error }

  define_method(:reads) { |scope = pinned| described_class.new(client: client, scope: scope) }
  define_method(:answer) do |path, body, query: nil|
    stub = stub_request(:get, "#{api}#{path}")
    stub = stub.with(query: query) unless query.nil?
    stub.to_return(status: 200, body: body.to_json, headers: { "Content-Type" => "application/json" })
  end

  describe "#incidents" do
    it "lists the pinned services' incidents with the filters, newest first, and drops any other service's" do
      other = PagerdutyApi.incident(id: "QOTHER", service: PagerdutyApi::SEARCH)
      stub = answer("/incidents", { incidents: [PagerdutyApi.incident, other, "junk"], more: true },
                    query: { "service_ids" => ["PF9KMXH"], "statuses" => %w[triggered acknowledged],
                             "urgencies" => ["high"], "since" => "2026-11-12T00:00:00Z", "until" => "2026-11-13",
                             "limit" => "10", "offset" => "20", "sort_by" => "created_at:desc", "time_zone" => "UTC" })
      text = reads.incidents(statuses: %w[triggered acknowledged], urgency: "high", since: "2026-11-12T00:00:00Z",
                             until_time: "2026-11-13", limit: 10, offset: 20)
      expect(stub).to have_been_requested
      expect(text.lines.map(&:chomp)).to eq(
        ["1 incidents (offset 20); more: call again with offset 30", Fleet::MCP::Pagerduty::Format.incident_row(
          PagerdutyApi.incident
        )]
      )
    end

    it "asks for one service, clamps paging, and refuses an unpinned service or a bad filter" do
      stub = answer("/incidents", { incidents: [] },
                    query: { "service_ids" => ["PF9KMXH"], "limit" => "100", "offset" => "0",
                             "sort_by" => "created_at:desc", "time_zone" => "UTC" })
      expect(reads.incidents(service_id: "PF9KMXH", limit: 500, offset: -5)).to eq("0 incidents (offset 0)")
      expect(stub).to have_been_requested
      expect { reads.incidents(service_id: "PSEARCH") }.to raise_error(refused, /service PSEARCH is not one/)
      expect { reads.incidents(statuses: ["open"]) }.to raise_error(error, /"open" is not one of triggered/)
      expect { reads.incidents(since: "yesterday") }.to raise_error(error, /since must be ISO 8601/)
      expect { reads.incidents(limit: "many") }.to raise_error(error, /"many" is not a number/)
    end

    it "lists every service when unpinned, ignoring empty range bounds" do
      stub = answer("/incidents", { incidents: [] },
                    query: { "limit" => "25", "offset" => "0", "sort_by" => "created_at:desc", "time_zone" => "UTC" })
      expect(reads(open).incidents(since: " ")).to eq("0 incidents (offset 0)")
      expect(stub).to have_been_requested
      expect { reads(open).incidents(service_id: "../x") }.to raise_error(error, %r{"../x" is not a PagerDuty id})
    end
  end

  describe "#incident" do
    it "returns the incident with its latest alerts, timeline and notes" do
      answer("/incidents/Q2HSEC0VK4XUN2", { incident: PagerdutyApi.incident })
      answer("/incidents/Q2HSEC0VK4XUN2/alerts", { alerts: [PagerdutyApi.alert], total: 3 },
             query: { "limit" => "10", "sort_by" => "created_at:desc" })
      answer("/incidents/Q2HSEC0VK4XUN2/log_entries",
             { log_entries: [PagerdutyApi.log_entry(type: "acknowledge_log_entry", summary: "Acknowledged by Dana"),
                             PagerdutyApi.log_entry], more: true },
             query: { "limit" => "20", "is_overview" => "true", "time_zone" => "UTC" })
      notes = Array.new(7) { |i| PagerdutyApi.note(id: "N#{i}", content: "note #{i}") }
      answer("/incidents/Q2HSEC0VK4XUN2/notes", { notes: notes })
      text = reads.incident(incident_id: "Q2HSEC0VK4XUN2")
      expect(text).to include("alerts (1 of 3):\n  PALERT1 [triggered critical]",
                              "timeline (latest first) (2 of more):\n  2026-11-12T18:45:21Z acknowledge by Prometheus",
                              "notes (latest 5):\n  2026-11-12T18:50:00Z Dana Oncall: note 2")
      expect(text).not_to include("note 1")
    end

    it "leaves out empty sections" do
      answer("/incidents/Q1", { incident: PagerdutyApi.incident(id: "Q1") })
      answer("/incidents/Q1/alerts", { alerts: [] }, query: hash_including({}))
      answer("/incidents/Q1/log_entries", { log_entries: [PagerdutyApi.log_entry] }, query: hash_including({}))
      answer("/incidents/Q1/notes", {})
      text = reads.incident(incident_id: "Q1")
      expect(text).to include("timeline (latest first) (1 of 1):")
      expect(text).not_to include("alerts", "notes")
    end

    it "refuses an incident on an unpinned service without returning its content, and an unknown one" do
      answer("/incidents/QOTHER", { incident: PagerdutyApi.incident(id: "QOTHER", service: PagerdutyApi::SEARCH,
                                                                    title: "secret search outage") })
      expect { reads.incident(incident_id: "QOTHER") }.to raise_error(refused) { |e|
        expect(e.message).not_to include("secret")
      }
      expect(a_request(:get, %r{/incidents/QOTHER/})).not_to have_been_made
      answer("/incidents/QNONE", {})
      expect { reads.incident(incident_id: "QNONE") }.to raise_error(error, "pagerduty: no incident QNONE")
    end
  end

  describe "#oncall" do
    let(:oncalls) do
      { oncalls: [PagerdutyApi.oncall(level: 2, user: PagerdutyApi::LEE),
                  PagerdutyApi.oncall(level: 1, user: PagerdutyApi::DANA), "junk"] }
    end

    it "finds a service's escalation policy and lists who is on call by level" do
      answer("/services/PF9KMXH", { service: PagerdutyApi.service })
      stub = answer("/oncalls", oncalls,
                    query: { "escalation_policy_ids" => ["PUS0KTE"], "earliest" => "true", "time_zone" => "UTC" })
      expect(reads.oncall(service_id: "PF9KMXH").lines.map(&:chomp)).to eq(
        ["on call now for escalation policy PUS0KTE:",
         "level 1: Dana Oncall (PTUXL6G) via Payments Primary Rotation (PSCHED1) until 2026-11-13T09:00:00Z",
         "level 2: Lee Secondary (PLEE001) via Payments Primary Rotation (PSCHED1) until 2026-11-13T09:00:00Z"]
      )
      expect(stub).to have_been_requested
    end

    it "takes an escalation policy of a pinned service, and refuses any other" do
      answer("/services/PF9KMXH", { service: PagerdutyApi.service })
      answer("/oncalls", oncalls, query: hash_including({}))
      expect(reads.oncall(escalation_policy_id: "PUS0KTE")).to start_with("on call now for escalation policy PUS0KTE")
      expect { reads.oncall(escalation_policy_id: "PSRCHEP") }.to raise_error(refused, /escalation policy PSRCHEP/)
      expect { reads.oncall(service_id: "PSEARCH") }.to raise_error(refused)
      answer("/services/PF9KMXH", {}) # a pinned service PagerDuty no longer has
      expect { reads.oncall(escalation_policy_id: "PUS0KTE") }.to raise_error(refused)
    end

    it "needs exactly one of service and escalation policy, and a service with a policy" do
      expect { reads.oncall }.to raise_error(error, /give service_id or escalation_policy_id$/)
      expect { reads.oncall(service_id: "P1", escalation_policy_id: "E1") }.to raise_error(error, /not both/)
      answer("/services/PF9KMXH", {})
      expect { reads.oncall(service_id: "PF9KMXH") }.to raise_error(error, /escalation policy of PF9KMXH/)
    end
  end

  describe "#services" do
    it "returns only the pinned services, looked up by id with integrations, filtered by name" do
      answer("/services/PF9KMXH", { service: PagerdutyApi.service }, query: { "include" => ["integrations"] })
      expect(reads.services.lines.map(&:chomp)).to eq(["1 services", Fleet::MCP::Pagerduty::Format.service_row(
        PagerdutyApi.service
      )])
      expect(reads.services(query: "search")).to eq("0 services")
    end

    it "searches every service when unpinned" do
      stub = answer("/services", { services: [PagerdutyApi.service], more: true },
                    query: { "limit" => "5", "include" => ["integrations"], "sort_by" => "name", "query" => "pay" })
      expect(reads(open).services(query: "pay", limit: 5)).to start_with("1 services; more match: narrow the query\n")
      expect(stub).to have_been_requested
      answer("/services", { services: [] },
             query: { "limit" => "25", "include" => ["integrations"], "sort_by" => "name" })
      expect(reads(open).services(query: "")).to eq("0 services")
    end
  end

  describe "#change_events" do
    it "lists a pinned service's change events newest first, dropping other services'" do
      events = [PagerdutyApi.change_event(timestamp: "2026-11-12T10:00:00Z", summary: "older"),
                PagerdutyApi.change_event(timestamp: "2026-11-12T18:30:00Z", summary: "newer"),
                PagerdutyApi.change_event(service: PagerdutyApi::SEARCH, summary: "search deploy")]
      stub = answer("/services/PF9KMXH/change_events", { change_events: events },
                    query: { "since" => "2026-11-12T00:00:00Z", "limit" => "25" })
      text = reads.change_events(service_id: "PF9KMXH", since: "2026-11-12T00:00:00Z")
      expect(stub).to have_been_requested
      expect(text.lines.map { |l| l[/: (\w+)/, 1] }).to eq([nil, "newer", "older"])
    end

    it "needs a service when pinned, refuses an unpinned one, and lists every change when unpinned" do
      expect { reads.change_events }.to raise_error(refused, /service_id is required, one of PF9KMXH/)
      expect { reads.change_events(service_id: "PSEARCH") }.to raise_error(refused)
      answer("/change_events", { change_events: [{ "timestamp" => "t", "summary" => "no service" }] },
             query: { "limit" => "3" })
      expect(reads(open).change_events(limit: 3)).to eq("1 change events\nt []: no service")
    end
  end
end

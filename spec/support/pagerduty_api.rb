# typed: false
# frozen_string_literal: true

# PagerDuty REST API v2 objects as the API returns them (trimmed to the fields the platform
# reads, plus the references' self/html_url noise), for the pagerduty tool service's unit
# specs and the e2e fake PagerDuty API (spec/e2e/support/fake_pagerduty.rb).
module PagerdutyApi
  module_function

  def ref(type, id, summary)
    { "id" => id, "type" => "#{type}_reference", "summary" => summary,
      "self" => "https://api.pagerduty.com/#{type}s/#{id}", "html_url" => "https://acme.pagerduty.com/#{type}s/#{id}" }
  end

  PAYMENTS = ["PF9KMXH", "Payments API"].freeze
  SEARCH = %w[PSEARCH Search].freeze
  PAYMENTS_POLICY = ["PUS0KTE", "Payments Primary"].freeze
  SEARCH_POLICY = ["PSRCHEP", "Search Primary"].freeze
  DANA = ["PTUXL6G", "Dana Oncall"].freeze
  LEE = ["PLEE001", "Lee Secondary"].freeze

  # rubocop:disable Metrics/ParameterLists
  def incident(id: "Q2HSEC0VK4XUN2", number: 4211, status: "triggered", service: PAYMENTS, urgency: "high",
               title: "payments-api: 5xx rate above 5% for 10m", policy: PAYMENTS_POLICY, level: 1,
               assignees: [DANA], key: "d3640fbd41094207a1c11e58e46b1662", created_at: "2026-11-12T18:45:21Z")
    # rubocop:enable Metrics/ParameterLists
    { "id" => id, "type" => "incident", "summary" => "[##{number}] #{title}", "incident_number" => number,
      "number" => number, "title" => title, "status" => status, "urgency" => urgency, "incident_key" => key,
      "created_at" => created_at, "html_url" => "https://acme.pagerduty.com/incidents/#{id}",
      "service" => ref("service", *service), "escalation_policy" => ref("escalation_policy", *policy),
      "escalation_level" => level, "priority" => ref("priority", "PSO75BM", "P1"),
      "assignments" => assignees.map do |user|
        { "at" => created_at, "assignee" => ref("user", *user) }
      end,
      "last_status_change_at" => created_at, "last_status_change_by" => ref("service", *service),
      "body" => { "type" => "incident_body", "details" => "5xx ratio 7.2% on payments-api since 18:35 UTC" } }
  end

  def alert(id: "PALERT1", summary: "HighErrorRate payments-api", status: "triggered",
            created_at: "2026-11-12T18:45:20Z")
    { "id" => id, "type" => "alert", "summary" => summary, "status" => status, "severity" => "critical",
      "created_at" => created_at, "alert_key" => "abc" }
  end

  def log_entry(type: "trigger_log_entry", summary: "Triggered through the API.", created_at: "2026-11-12T18:45:21Z",
                agent: %w[PROMSVC Prometheus])
    { "id" => "R#{created_at.delete('^0-9')}", "type" => type, "summary" => summary, "created_at" => created_at,
      "agent" => agent && ref("service", *agent), "channel" => { "type" => "api" } }
  end

  def note(id: "PNOTE01", content: "Looking at the payments-api deploy.", user: DANA,
           created_at: "2026-11-12T18:50:00Z")
    { "id" => id, "content" => content, "created_at" => created_at, "user" => ref("user", *user) }
  end

  def oncall(level:, user:, schedule: ["PSCHED1", "Payments Primary Rotation"], ends: "2026-11-13T09:00:00Z",
             policy: PAYMENTS_POLICY)
    { "escalation_level" => level, "user" => ref("user", *user),
      "escalation_policy" => ref("escalation_policy", *policy),
      "schedule" => schedule && ref("schedule", *schedule), "start" => "2026-11-12T09:00:00Z", "end" => ends }
  end

  def service(id: PAYMENTS[0], name: PAYMENTS[1], policy: PAYMENTS_POLICY)
    { "id" => id, "type" => "service", "name" => name, "summary" => name, "status" => "critical",
      "escalation_policy" => ref("escalation_policy", *policy),
      "integrations" => [ref("events_api_v2_inbound_integration", "PINT001", "Prometheus")] }
  end

  def change_event(summary: "Deploy payments-api v1.42.0", service: PAYMENTS, timestamp: "2026-11-12T18:30:00Z")
    { "id" => "CE#{timestamp.delete('^0-9')}", "type" => "change_event", "summary" => summary,
      "timestamp" => timestamp, "source" => "argo-cd", "services" => [ref("service", *service)],
      "links" => [{ "href" => "https://github.example/acme/payments/pull/812", "text" => "PR 812" }],
      "custom_details" => { "version" => "1.42.0", "author" => "kim" } }
  end
end

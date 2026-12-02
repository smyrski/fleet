# typed: strict
# frozen_string_literal: true

require "digest"
require "openssl"
require "rack/utils"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/gateway/alertmanager"
require "fleet/gateway/http_error"

module Fleet
  module Gateway
    # PagerDuty Webhooks v3 (design §7.6, ADR-0011 §5): signature verification and the
    # normalization of one webhook delivery (`{"event": {...}}`) into a TriggerEvent.
    #
    # - The event id is derived from the agent and PagerDuty's `event.id`, which PagerDuty
    #   keeps across its retries, so a redelivery is the same trigger event and the
    #   gateway's event-id receipt starts at most one run for it.
    # - The dedupe key is the incident id (`pagerduty:<incident id>`): one open run per
    #   incident, and every later event of the incident addresses that run's workflow.
    # - `urgency: high` is `priority: critical` (design §13); anything else is normal.
    module Pagerduty
      extend T::Sig

      SOURCE = "pagerduty"
      SIGNATURE_HEADER = "X-PagerDuty-Signature"
      SIGNATURE_PREFIX = "v1="
      # PagerDuty's subscription test (`pagey.ping`); it starts nothing.
      PING_PREFIX = "pagey."
      PRIORITY_BY_URGENCY = T.let({ "high" => "critical" }.freeze, T::Hash[String, String])
      EVENT_KEYS = %w[id event_type resource_type occurred_at].freeze

      # One parsed delivery: the TriggerEvent, or nil for a ping.
      class Delivery < T::Struct
        const :event_type, String
        const :event, T.nilable(Contracts::TriggerEvent), default: nil
        const :incident, T::Boolean, default: false
      end

      # The FLEET_WEBHOOK_SECRETS key of an agent's own subscription secret. PagerDuty
      # generates one secret per subscription, and a subscription posts to one agent's URL,
      # so each agent may have its own; the `pagerduty` key is the fallback for every agent.
      sig { params(agent: Contracts::AgentRef).returns(String) }
      def self.secret_key(agent)
        "#{SOURCE}:#{agent}"
      end

      # True when any `v1=<hex>` value of the X-PagerDuty-Signature header (a comma-separated
      # list; PagerDuty sends several while a secret rotates) is the HMAC-SHA256 of the raw
      # body under `secret`. Each comparison is constant-time.
      sig { params(header: T.nilable(String), body: String, secret: T.nilable(String)).returns(T::Boolean) }
      def self.signed?(header, body, secret)
        return false if header.nil? || secret.nil? || secret.empty?

        expected = OpenSSL::HMAC.hexdigest("SHA256", secret, body)
        header.split(",").map(&:strip).any? do |value|
          value.start_with?(SIGNATURE_PREFIX) &&
            Rack::Utils.secure_compare(value.delete_prefix(SIGNATURE_PREFIX).downcase, expected)
        end
      end

      # The header value PagerDuty would send for `body` under `secret` (for tests and tools).
      sig { params(body: String, secret: String).returns(String) }
      def self.sign(body, secret)
        SIGNATURE_PREFIX + OpenSSL::HMAC.hexdigest("SHA256", secret, body)
      end

      sig do
        params(payload: T::Hash[String, T.untyped], agent: Contracts::AgentRef, received_at: String).returns(Delivery)
      end
      def self.parse(payload, agent:, received_at:)
        envelope = payload["event"]
        raise HttpError.new(400, "pagerduty payload must contain an event object") unless envelope.is_a?(Hash)

        id, event_type = envelope.values_at("id", "event_type")
        unless [id, event_type].all? { |v| v.is_a?(String) && !v.empty? }
          raise HttpError.new(400, "pagerduty event must have an id and an event_type")
        end
        return Delivery.new(event_type: event_type) if event_type.start_with?(PING_PREFIX)

        data = envelope["data"].is_a?(Hash) ? envelope["data"] : {}
        incident = incident_of(data)
        Delivery.new(event_type: event_type, incident: !incident.nil?,
                     event: event(envelope, data, incident, agent: agent, received_at: received_at))
      end

      # The incident an event is about: `data` itself for incident events, or the incident
      # reference a note, responder or status update carries. Nil for other resources.
      sig { params(data: T::Hash[String, T.untyped]).returns(T.nilable(T::Hash[String, T.untyped])) }
      def self.incident_of(data)
        candidate = data["type"] == "incident" ? data : data["incident"]
        candidate.is_a?(Hash) && text(candidate["id"]) ? candidate : nil
      end

      sig do
        params(envelope: T::Hash[String, T.untyped], data: T::Hash[String, T.untyped],
               incident: T.nilable(T::Hash[String, T.untyped]), agent: Contracts::AgentRef, received_at: String)
          .returns(Contracts::TriggerEvent)
      end
      def self.event(envelope, data, incident, agent:, received_at:)
        summary = incident ? incident_summary(incident) : {}
        payload = { "event" => event_summary(envelope), "incident" => summary }
        payload["data"] = data unless data["type"] == "incident"
        Contracts::TriggerEvent.new(
          id: "evt_pd_#{Digest::SHA256.hexdigest("#{agent}\n#{envelope['id']}")[0, 32]}", source: SOURCE,
          received_at: received_at, agent: agent, dedupe_key: dedupe_key(envelope, data, incident),
          caller: Contracts::Caller.new(type: "service", id: SOURCE), payload: payload,
          labels: labels(envelope, summary), priority: PRIORITY_BY_URGENCY.fetch(summary["urgency"].to_s, "normal")
        )
      end

      sig do
        params(envelope: T::Hash[String, T.untyped], data: T::Hash[String, T.untyped],
               incident: T.nilable(T::Hash[String, T.untyped])).returns(String)
      end
      def self.dedupe_key(envelope, data, incident)
        return "#{SOURCE}:#{incident['id']}" if incident

        "#{SOURCE}:#{envelope['resource_type'] || 'unknown'}:#{text(data['id']) || envelope['id']}"
      end

      # What happened and who did it: the event fields plus the acting user or integration
      # and the client that sent it.
      sig { params(envelope: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def self.event_summary(envelope)
        summary = EVENT_KEYS.to_h { |key| [key, envelope[key]] }
        summary["agent"] = reference(envelope["agent"]) if envelope["agent"].is_a?(Hash)
        summary["client"] = envelope["client"] if envelope["client"].is_a?(Hash)
        summary
      end

      # The incident as the run reads it. References (service, assignees, escalation policy,
      # teams) become `{id, name}`; the priority is its name (`P1`). A field the event does
      # not carry is left out, so a note's incident reference maps to its id and title only.
      sig { params(incident: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def self.incident_summary(incident)
        summary = %w[id number title status urgency html_url incident_key created_at resolve_reason]
                  .to_h { |key| [key, incident[key]] }
        summary["title"] ||= incident["summary"]
        summary["service"] = reference(incident["service"])
        summary["escalation_policy"] = reference(incident["escalation_policy"])
        summary["assignees"] = references(incident["assignees"])
        summary["teams"] = references(incident["teams"])
        summary["priority"] = incident["priority"].is_a?(Hash) ? incident["priority"]["summary"] : nil
        details = incident.dig("body", "details")
        summary["body_details"] = details unless details.nil?
        summary.compact.reject { |_, v| v == [] }
      end

      sig { params(value: T.untyped).returns(T.nilable(T::Hash[String, T.untyped])) }
      def self.reference(value)
        return nil unless value.is_a?(Hash)

        { "id" => value["id"], "name" => value["summary"] || value["name"] }.compact
      end

      sig { params(value: T.untyped).returns(T::Array[T::Hash[String, T.untyped]]) }
      def self.references(value)
        return [] unless value.is_a?(Array)

        value.filter_map { |entry| reference(entry) }
      end

      sig do
        params(envelope: T::Hash[String, T.untyped], summary: T::Hash[String, T.untyped])
          .returns(T::Hash[String, String])
      end
      def self.labels(envelope, summary)
        service = summary["service"] || {}
        Alertmanager.string_map({ "event_type" => envelope["event_type"], "incident_id" => summary["id"],
                                  "service_id" => service["id"], "service" => service["name"],
                                  "urgency" => summary["urgency"], "status" => summary["status"] }.compact)
      end

      sig { params(value: T.untyped).returns(T.nilable(String)) }
      def self.text(value)
        value.is_a?(String) && !value.empty? ? value : nil
      end
    end
  end
end

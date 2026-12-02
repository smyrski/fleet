# typed: strict
# frozen_string_literal: true

require "digest"
require "json"
require "fleet/contracts"
require "fleet/gateway/ids"

module Fleet
  module Gateway
    # Normalizes an Alertmanager v4 webhook payload into one TriggerEvent per alert
    # (design §7.1: one run per alert fingerprint). Group-level fields ride along in the
    # payload; alert labels become event labels; severity maps to priority. Grafana unified
    # alerting sends the same envelope and reuses this normalization (see Grafana).
    module Alertmanager
      extend T::Sig

      SOURCE = "alertmanager"
      PRIORITY_BY_SEVERITY = T.let({ "critical" => "critical", "info" => "low" }.freeze, T::Hash[String, String])
      GROUP_KEYS = %w[receiver status groupKey groupLabels commonLabels commonAnnotations externalURL].freeze

      sig do
        params(payload: T::Hash[String, T.untyped], agent: Contracts::AgentRef, received_at: String)
          .returns(T::Array[Contracts::TriggerEvent])
      end
      def self.events(payload, agent:, received_at:)
        normalize(payload, source: SOURCE, group_keys: GROUP_KEYS, agent: agent, received_at: received_at)
      end

      # One event per entry of `payload["alerts"]`, tagged with `source`; `group_keys` are the
      # notification-level fields copied into every event's payload.
      sig do
        params(payload: T::Hash[String, T.untyped], source: String, group_keys: T::Array[String],
               agent: Contracts::AgentRef, received_at: String).returns(T::Array[Contracts::TriggerEvent])
      end
      def self.normalize(payload, source:, group_keys:, agent:, received_at:)
        alerts = payload["alerts"]
        raise HttpError.new(400, "#{source} payload must contain an alerts array") unless alerts.is_a?(Array)

        group = group_keys.select { |key| payload.key?(key) }.to_h { |key| [key, payload[key]] }
        alerts.map do |alert|
          raise HttpError.new(400, "each alert must be an object") unless alert.is_a?(Hash)

          event(alert, group, source: source, agent: agent, received_at: received_at)
        end
      end

      sig { params(event: Contracts::TriggerEvent).returns(T::Boolean) }
      def self.resolved?(event)
        event.payload.dig("alert", "status") == "resolved"
      end

      sig do
        params(alert: T::Hash[String, T.untyped], group: T::Hash[String, T.untyped], source: String,
               agent: Contracts::AgentRef, received_at: String).returns(Contracts::TriggerEvent)
      end
      def self.event(alert, group, source:, agent:, received_at:)
        labels = string_map(alert["labels"])
        Contracts::TriggerEvent.new(
          id: Ids.event_id, source: source, received_at: received_at, agent: agent,
          dedupe_key: "alert:#{fingerprint(alert, labels)}",
          caller: Contracts::Caller.new(type: "service", id: source),
          payload: group.merge("alert" => alert), labels: labels,
          priority: PRIORITY_BY_SEVERITY.fetch(labels.fetch("severity", ""), "normal")
        )
      end

      # Alertmanager and Grafana always send a fingerprint; a hash of the labels stands in if it is absent.
      sig { params(alert: T::Hash[String, T.untyped], labels: T::Hash[String, String]).returns(String) }
      def self.fingerprint(alert, labels)
        value = alert["fingerprint"]
        value.is_a?(String) && !value.empty? ? value : Digest::SHA256.hexdigest(JSON.generate(labels.sort.to_h))
      end

      sig { params(value: T.untyped).returns(T::Hash[String, String]) }
      def self.string_map(value)
        return {} unless value.is_a?(Hash)

        value.to_h { |k, v| [k.to_s, v.to_s] }
      end
    end
  end
end

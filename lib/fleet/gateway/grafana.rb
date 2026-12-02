# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/gateway/alertmanager"

module Fleet
  module Gateway
    # Normalizes a Grafana unified alerting webhook (contact point type "webhook", payload
    # version 1) into one TriggerEvent per alert (design §7.1). Grafana's envelope is
    # Alertmanager's plus a few notification-level fields, so the alert fingerprint, labels,
    # priority, and firing/resolved status are handled exactly as for Alertmanager.
    module Grafana
      extend T::Sig

      SOURCE = "grafana"
      GROUP_KEYS = T.let((Alertmanager::GROUP_KEYS + %w[orgId title state message truncatedAlerts]).freeze,
                         T::Array[String])

      sig do
        params(payload: T::Hash[String, T.untyped], agent: Contracts::AgentRef, received_at: String)
          .returns(T::Array[Contracts::TriggerEvent])
      end
      def self.events(payload, agent:, received_at:)
        Alertmanager.normalize(payload, source: SOURCE, group_keys: GROUP_KEYS, agent: agent, received_at: received_at)
      end
    end
  end
end

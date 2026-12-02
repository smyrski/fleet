# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"

module Fleet
  module Workflows
    # The user message a `trigger_update` signal becomes (design §7.3 step 5, §7.6): the
    # update's payload as JSON, after a line that says what happened when the source is
    # one the loop understands. A resolved alert (Alertmanager, Grafana) or a resolved
    # PagerDuty incident tells the agent it may wrap up; any other PagerDuty incident
    # event (acknowledged, annotated, reassigned, ...) is named with who did it. The run
    # itself decides when to finish. Pure, so it is replay-safe inside the workflow.
    module TriggerNote
      extend T::Sig

      ALERT_RESOLVED = "The triggering alert has resolved. Finish once nothing is left to report."
      INCIDENT_RESOLVED = "The triggering PagerDuty incident has resolved. Finish once nothing is left to report."

      sig { params(payload: T::Hash[String, T.untyped]).returns(String) }
      def self.message(payload)
        note = headline(payload)
        update = "Trigger update:\n#{JSON.generate(payload)}"
        note ? "#{note}\n#{update}" : update
      end

      sig { params(payload: T::Hash[String, T.untyped]).returns(T.nilable(String)) }
      def self.headline(payload)
        alert = payload["alert"]
        return ALERT_RESOLVED if alert.is_a?(Hash) && alert["status"] == "resolved"

        pagerduty(payload["event"])
      end

      sig { params(event: T.untyped).returns(T.nilable(String)) }
      def self.pagerduty(event)
        type = event.is_a?(Hash) ? event["event_type"] : nil
        return nil unless type.is_a?(String) && type.start_with?("incident.")
        return INCIDENT_RESOLVED if type == "incident.resolved"

        actor = event["agent"].is_a?(Hash) ? event["agent"]["name"] : nil
        line = "PagerDuty update on the triggering incident: #{type}"
        actor ? "#{line} by #{actor}." : "#{line}."
      end
    end
  end
end

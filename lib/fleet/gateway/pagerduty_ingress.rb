# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/schema/pagerduty_trigger"
require "fleet/gateway/http_error"
require "fleet/gateway/ingress"
require "fleet/gateway/pagerduty"

module Fleet
  module Gateway
    # Routes one PagerDuty v3 webhook delivery (design §7.6) through the Ingress. The active
    # version's `pagerduty` triggers decide:
    #
    # - a ping (`pagey.ping`) answers 200 and records nothing;
    # - an incident event one trigger's filters match starts a run (Ingress#accept, with
    #   that trigger's index for its `max_parallel`);
    # - an event whose type a trigger starts runs on, but whose service or urgency no trigger
    #   matches, is ignored: 200 with the reason, recorded as a rejected trigger event;
    # - any other incident event (acknowledged, resolved, annotated, escalated, reassigned,
    #   priority updated, ...) is a follow-up, signaled to the incident's open run as
    #   `trigger_update` (Ingress#signal_update) unless the triggers set `on_resolve: ignore`;
    # - an event about something other than an incident, or for an agent without a
    #   `pagerduty` trigger, is ignored and recorded.
    #
    # Every answer but a refused admission (503) or a failed start (502) is 2xx, so
    # PagerDuty does not retry deliveries the agent chose not to act on.
    class PagerdutyIngress
      extend T::Sig

      sig { params(ingress: Ingress).void }
      def initialize(ingress)
        @ingress = ingress
      end

      sig do
        params(payload: T::Hash[String, T.untyped], agent: Contracts::AgentRef, received_at: String).returns(Outcome)
      end
      def deliver(payload, agent:, received_at:)
        delivery = Pagerduty.parse(payload, agent: agent, received_at: received_at)
        event = delivery.event
        return Outcome.new(status: 200, body: { "ping" => true, "event_type" => delivery.event_type }) if event.nil?

        triggers = @ingress.agent_version(agent).triggers
        route(event, delivery, triggers)
      end

      private

      sig do
        params(event: Contracts::TriggerEvent, delivery: Pagerduty::Delivery,
               triggers: T::Array[T::Hash[String, T.untyped]]).returns(Outcome)
      end
      def route(event, delivery, triggers)
        candidates = triggers.each_with_index.select { |config, _| config["type"] == Pagerduty::SOURCE }
        return @ingress.ignore(event, "agent has no pagerduty trigger") if candidates.empty?
        return @ingress.ignore(event, "#{delivery.event_type} is not an incident event") unless delivery.incident

        starting = starting(candidates, delivery.event_type)
        return @ingress.signal_update(event) if starting.empty?

        reasons = starting.map { |trigger, index| [mismatch(event, trigger), index] }
        matched = reasons.find { |reason, _| reason.nil? }
        return @ingress.accept(event, trigger_index: matched.last) if matched

        @ingress.ignore(event, T.must(reasons.first).first.to_s)
      end

      # The `pagerduty` triggers, with their indexes, that start runs on `event_type`.
      sig do
        params(candidates: T::Array[[T::Hash[String, T.untyped], Integer]], event_type: String)
          .returns(T::Array[[Schema::PagerdutyTrigger, Integer]])
      end
      def starting(candidates, event_type)
        candidates.map { |config, index| [Schema::PagerdutyTrigger.parse(config), index] }
                  .select { |trigger, _| trigger.event_types.include?(event_type) }
      end

      sig { params(event: Contracts::TriggerEvent, trigger: Schema::PagerdutyTrigger).returns(T.nilable(String)) }
      def mismatch(event, trigger)
        incident = event.payload.fetch("incident")
        service = incident["service"] || {}
        trigger.mismatch(event_type: event.labels.fetch("event_type"), service_id: service["id"],
                         service_name: service["name"], urgency: incident["urgency"])
      end
    end
  end
end

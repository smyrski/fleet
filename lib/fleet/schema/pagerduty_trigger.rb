# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Schema
    # A `pagerduty` trigger from agent.yaml, typed (design §7.6, ADR-0011 §5). Its filters
    # decide which PagerDuty v3 webhook events start a run: the event type, the incident's
    # service (id or name) and its urgency. Every other incident event for an open run is a
    # follow-up the gateway signals to it. The validator and the gateway both read this
    # class, so they agree on the defaults and the known values.
    class PagerdutyTrigger < T::Struct
      extend T::Sig

      DEFAULT_EVENT_TYPES = ["incident.triggered"].freeze
      URGENCIES = %w[high low].freeze
      # The incident event types of PagerDuty's v3 webhooks. A trigger may start a run on any
      # of them; `incident.triggered` is the usual one (`incident.reopened` and
      # `incident.escalated` are the others that make sense).
      INCIDENT_EVENT_TYPES = %w[
        incident.acknowledged incident.annotated incident.conference_bridge.updated
        incident.custom_field_values.updated incident.delegated incident.escalated incident.incident_type.changed
        incident.priority_updated incident.reassigned incident.reopened incident.resolved incident.responder.added
        incident.responder.replied incident.status_update_published incident.triggered incident.unacknowledged
        incident.workflow.completed incident.workflow.started
      ].freeze

      const :event_types, T::Array[String], default: DEFAULT_EVENT_TYPES
      const :services, T::Array[String], default: []
      const :urgencies, T::Array[String], default: []

      # Parses the verbatim trigger hash (as stored on the agent version). An absent filter
      # matches everything; `event_types` defaults to `incident.triggered`.
      sig { params(config: T::Hash[String, T.untyped]).returns(PagerdutyTrigger) }
      def self.parse(config)
        new(event_types: strings(config["event_types"]) || DEFAULT_EVENT_TYPES,
            services: strings(config["services"]) || [], urgencies: strings(config["urgencies"]) || [])
      end

      sig { params(value: T.untyped).returns(T.nilable(T::Array[String])) }
      def self.strings(value)
        value.is_a?(Array) ? value.map(&:to_s) : nil
      end

      # Problems with a trigger the schema has already shaped, as `[field, message]` pairs
      # for the validator (`fleet validate`).
      sig { params(config: T::Hash[String, T.untyped]).returns(T::Array[[String, String]]) }
      def self.problems(config)
        problems = T.let([], T::Array[[String, String]])
        { "event_types" => INCIDENT_EVENT_TYPES, "urgencies" => URGENCIES, "services" => nil }.each do |field, known|
          list = config[field]
          next unless list.is_a?(Array)

          problems.concat(list_problems(field, list, known).map { |m| [field, m] })
        end
        problems
      end

      sig do
        params(field: String, list: T::Array[T.untyped], known: T.nilable(T::Array[String])).returns(T::Array[String])
      end
      def self.list_problems(field, list, known)
        return ["#{field} must not be empty; leave it out to match every value"] if list.empty?

        errors = list.none? { |v| v.to_s.strip.empty? } ? [] : ["#{field} must not contain empty values"]
        errors << "#{field} lists a value twice" if list.uniq.size < list.size
        return errors if known.nil?

        unknown = list.map(&:to_s) - known
        errors << "#{field} has unknown #{unknown.join(', ')}; expected #{known.join(', ')}" unless unknown.empty?
        errors
      end

      # Why an incident event of `event_type` for a service (`service_id`, `service_name`)
      # with `urgency` does not start a run under this trigger, or nil when it does.
      sig do
        params(event_type: String, service_id: T.nilable(String), service_name: T.nilable(String),
               urgency: T.nilable(String)).returns(T.nilable(String))
      end
      def mismatch(event_type:, service_id:, service_name:, urgency:)
        return "event type #{event_type} is not in event_types" unless event_types.include?(event_type)
        unless services.empty? || services.include?(service_id) || services.include?(service_name)
          return "service #{service_name || service_id || 'unknown'} is not in services"
        end
        return nil if urgencies.empty? || urgencies.include?(urgency)

        "urgency #{urgency || 'unknown'} is not in urgencies"
      end
    end
  end
end

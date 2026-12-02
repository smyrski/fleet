# typed: strict
# frozen_string_literal: true

require "digest"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/schema/queue_trigger"
require "fleet/gateway/alertmanager"
require "fleet/gateway/http_error"

module Fleet
  module Gateway
    # Turns one queue message, as a control-worker consumer hands it over, into a
    # TriggerEvent (design §7.5). The trigger is read from the active agent version by its
    # index, so the mapping and the dedupe key follow the reviewed agent.yaml, never the
    # consumer.
    #
    # The event id is derived from the consumer and the dedupe key, as for database rows:
    # a redelivered message, or a second message with the same key, arrives as the same
    # event, and the gateway's event-id receipt starts at most one run for it in the dedupe
    # window. A message the trigger cannot map (a body that is not a JSON object, a dedupe
    # field it lacks) still becomes an event, keyed by its message id, so the rejection is
    # recorded with the message in it.
    module QueueMessage
      extend T::Sig

      SOURCE = "queue"
      FIELDS = %w[consumer message_id body].freeze

      class Built < T::Struct
        const :event, Contracts::TriggerEvent
        const :invalid, T.nilable(String), default: nil
      end

      sig do
        params(body: T::Hash[String, T.untyped], agent: Contracts::AgentRef,
               triggers: T::Array[T::Hash[String, T.untyped]], received_at: String).returns(Built)
      end
      def self.build(body, agent:, triggers:, received_at:)
        consumer, message_id, text = FIELDS.map { |f| body[f] }
        unless [consumer, message_id, text].all? { |v| v.is_a?(String) && !v.empty? }
          raise HttpError.new(400, "consumer, message_id and body are required")
        end

        index = body["trigger_index"]
        trigger = trigger_at(triggers, index, agent)
        attributes = Alertmanager.string_map(body["attributes"])
        message_attributes = Alertmanager.string_map(body["message_attributes"])
        payload = { "consumer" => consumer, "queue" => trigger.queue, "message_id" => message_id,
                    "attributes" => attributes, "message_attributes" => message_attributes }
        begin
          message = trigger.parse_body(text)
          value = trigger.dedupe_value(message: message, message_id: message_id, attributes: attributes,
                                       message_attributes: message_attributes)
        rescue Schema::QueueTrigger::InvalidMessage => e
          event = event(agent, consumer, "queue:#{index}:invalid:#{message_id}", received_at,
                        payload.merge("body" => text))
          return Built.new(event: event, invalid: "invalid_message: #{e.message}")
        end
        Built.new(event: event(agent, consumer, "queue:#{index}:#{value}", received_at,
                               payload.merge("message" => message)))
      end

      # The queue trigger at `index` of the active version; 404 when there is none, which the
      # consumer treats as backpressure until its next sync stops it.
      sig do
        params(triggers: T::Array[T::Hash[String, T.untyped]], index: T.untyped, agent: Contracts::AgentRef)
          .returns(Schema::QueueTrigger)
      end
      def self.trigger_at(triggers, index, agent)
        config = index.is_a?(Integer) && index >= 0 ? triggers[index] : nil
        raise HttpError.new(404, "agent #{agent} has no queue trigger #{index.inspect}") unless
          config.is_a?(Hash) && config["type"] == SOURCE

        Schema::QueueTrigger.parse(config)
      end

      sig do
        params(agent: Contracts::AgentRef, consumer: String, dedupe_key: String, received_at: String,
               payload: T::Hash[String, T.untyped]).returns(Contracts::TriggerEvent)
      end
      def self.event(agent, consumer, dedupe_key, received_at, payload)
        Contracts::TriggerEvent.new(
          id: "evt_q_#{Digest::SHA256.hexdigest("#{consumer}\n#{dedupe_key}")[0, 32]}", source: SOURCE,
          received_at: received_at, agent: agent, dedupe_key: dedupe_key,
          caller: Contracts::Caller.new(type: "service", id: consumer), payload: payload,
          labels: { "consumer" => consumer }
        )
      end
    end
  end
end

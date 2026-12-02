# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Control
    # One message as a queue consumer received it (design §7.5). `receipt` is the
    # provider's handle for acknowledging this delivery (SQS's receipt handle), not the
    # message's identity; `id` is. Attribute values are strings: the provider's system
    # attributes (SentTimestamp, ApproximateReceiveCount, MessageDeduplicationId, ...) and
    # the producer's string message attributes.
    class ReceivedMessage < T::Struct
      const :id, String
      const :receipt, String
      const :body, String
      const :attributes, T::Hash[String, String], default: {}
      const :message_attributes, T::Hash[String, String], default: {}
    end

    # What a queue consumer needs from a queue provider. Amazon SQS is the one implementation
    # (Fleet::Control::QueueSources::Sqs); another provider (Kafka, say) implements the same
    # four calls with its own meaning of "hidden" and "acknowledged".
    module QueueSource
      extend T::Sig
      extend T::Helpers

      interface!

      # Long-polls for up to `max` messages, waiting at most `wait_seconds`, and hides those
      # it returns from other consumers for `visibility_seconds`.
      sig do
        abstract.params(max: Integer, wait_seconds: Integer, visibility_seconds: Integer)
                .returns(T::Array[ReceivedMessage])
      end
      def receive(max:, wait_seconds:, visibility_seconds:); end

      # Acknowledges the message: it is never delivered again.
      sig { abstract.params(message: ReceivedMessage).void }
      def delete(message); end

      # Hides the messages for another `seconds` from now (0 hands them straight back to
      # the queue). Returns the ones it could change; the others are no longer held by this
      # consumer (their receipt expired) and will be delivered again.
      sig { abstract.params(messages: T::Array[ReceivedMessage], seconds: Integer).returns(T::Array[ReceivedMessage]) }
      def change_visibility(messages, seconds); end
    end
  end
end

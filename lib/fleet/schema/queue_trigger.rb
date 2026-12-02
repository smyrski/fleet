# typed: strict
# frozen_string_literal: true

require "json"
require "uri"
require "sorbet-runtime"
require "fleet/schema/units"

module Fleet
  module Schema
    # A `queue` trigger from agent.yaml, typed (design §7.5). The control worker consumes the
    # queue and the gateway turns each message into a TriggerEvent; both read this class, so
    # the validator, the consumer and the gateway agree on every limit and on the dedupe key.
    class QueueTrigger < T::Struct
      extend T::Sig

      PROVIDERS = %w[sqs].freeze
      FORMATS = %w[json text].freeze
      # SQS returns at most ten messages per receive.
      MAX_BATCH = 10
      # Seconds a received message stays hidden from other consumers. The consumer extends it
      # while the gateway pushes back, so the floor only has to cover one delivery attempt (the
      # control worker gives the gateway 15s).
      MIN_VISIBILITY_SECONDS = 20
      MAX_VISIBILITY_SECONDS = 43_200 # SQS's own ceiling, twelve hours
      DEFAULT_VISIBILITY_SECONDS = 60
      # `https://<host>/<12-digit account>/<queue name>`, the form SQS returns from GetQueueUrl.
      QUEUE_PATH = %r{\A/[0-9]{12}/[A-Za-z0-9_-]{1,75}(\.fifo)?\z}
      AWS_HOST = /\.amazonaws\.com(\.cn)?\z/
      LOOPBACK = %w[127.0.0.1 localhost [::1]].freeze
      PLACEHOLDER = /\{\{(.*?)\}\}/
      # What a dedupe_key placeholder may name: the message id, a field of a JSON body, or a
      # message attribute.
      REFERENCE = /\A(message_id|message(\.[A-Za-z0-9_-]+)+|message_attributes\.[A-Za-z0-9_.-]+)\z/

      # A message the trigger cannot turn into an event. The gateway records it as a
      # rejected trigger event; the consumer then deletes it (design §7.5).
      class InvalidMessage < StandardError; end

      const :provider, String, default: "sqs"
      const :queue, String
      const :format, String, default: "json"
      const :batch_size, Integer, default: MAX_BATCH
      const :visibility_timeout_seconds, Integer, default: DEFAULT_VISIBILITY_SECONDS
      const :dedupe_key, T.nilable(String), default: nil

      # Parses the verbatim trigger hash (as stored on the agent version). Raises KeyError,
      # ArgumentError or TypeError on a field the validator should already have rejected.
      sig { params(config: T::Hash[String, T.untyped]).returns(QueueTrigger) }
      def self.parse(config)
        visibility = config["visibility_timeout"]
        new(provider: config.fetch("provider", "sqs"), queue: config.fetch("queue"),
            format: config.fetch("format", "json"), batch_size: Integer(config.fetch("batch_size", MAX_BATCH)),
            visibility_timeout_seconds: visibility ? Units.duration_seconds(visibility) : DEFAULT_VISIBILITY_SECONDS,
            dedupe_key: config["dedupe_key"])
      end

      # Problems with a trigger the schema has already shaped, as `[field, message]` pairs
      # for the validator (`fleet validate`).
      sig { params(config: T::Hash[String, T.untyped]).returns(T::Array[[String, String]]) }
      def self.problems(config)
        problems = T.let(queue_errors(config.fetch("queue")).map { |m| ["queue", m] }, T::Array[[String, String]])
        batch = config["batch_size"]
        problems << ["batch_size", "batch_size must be at most #{MAX_BATCH} (an SQS receive limit)"] if
          batch.is_a?(Integer) && batch > MAX_BATCH
        problems.concat(visibility_errors(config["visibility_timeout"]).map { |m| ["visibility_timeout", m] })
        template = config["dedupe_key"]
        problems.concat(template_errors(template, config.fetch("format", "json")).map { |m| ["dedupe_key", m] }) if
          template.is_a?(String)
        problems
      end

      # Problems with `queue`, or an empty list. HTTPS to an AWS host, or plain HTTP to a
      # loopback address for a local SQS-compatible service; never credentials in the URL.
      sig { params(url: String).returns(T::Array[String]) }
      def self.queue_errors(url)
        uri = URI.parse(url)
        host = uri.host.to_s.downcase
        errors = []
        unless (uri.scheme == "https" && host.match?(AWS_HOST)) || (uri.scheme == "http" && LOOPBACK.include?(host))
          errors << "queue must be an https URL on an amazonaws.com host (or http on a loopback address for a " \
                    "local SQS-compatible service)"
        end
        errors << "queue must not carry credentials; they come from the platform's AWS identity" if uri.userinfo
        errors << "queue must be <endpoint>/<12-digit account id>/<queue name>" unless uri.path.to_s.match?(QUEUE_PATH)
        errors << "queue must not have a query or fragment" unless uri.query.nil? && uri.fragment.nil?
        errors
      rescue URI::InvalidURIError
        ["queue is not a valid URL"]
      end

      sig { params(value: T.untyped).returns(T::Array[String]) }
      def self.visibility_errors(value)
        return [] unless value.is_a?(String) || value.is_a?(Integer)

        seconds = Units.duration_seconds(value)
        return [] if seconds.between?(MIN_VISIBILITY_SECONDS, MAX_VISIBILITY_SECONDS)

        ["visibility_timeout must be between #{MIN_VISIBILITY_SECONDS}s and #{MAX_VISIBILITY_SECONDS / 3600}h"]
      rescue ArgumentError => e
        [e.message]
      end

      # Every placeholder must name the message; a key with none would fold every message
      # into one run.
      sig { params(template: String, format: String).returns(T::Array[String]) }
      def self.template_errors(template, format)
        references = template.scan(PLACEHOLDER).map { |(inner)| inner.to_s.strip }
        return ["dedupe_key must reference the message, e.g. {{ message.id }} or {{ message_id }}"] if
          references.empty?

        references.filter_map do |ref|
          if !ref.match?(REFERENCE)
            "dedupe_key placeholder {{ #{ref} }} is not message_id, message.<field> or message_attributes.<name>"
          elsif format == "text" && ref.start_with?("message.")
            "dedupe_key placeholder {{ #{ref} }} needs format: json"
          end
        end
      end

      # The region to sign for: the one in an SQS host (`sqs.<region>.amazonaws.com`, VPC
      # endpoints included), nil for any other host.
      sig { returns(T.nilable(String)) }
      def region
        parts = URI.parse(queue).host.to_s.split(".")
        index = parts.index("sqs")
        index && parts[index + 1]
      end

      # The message body as the run sees it: the parsed object for `json`, the text for `text`.
      sig { params(body: String).returns(T.untyped) }
      def parse_body(body)
        return body if format == "text"

        parsed = JSON.parse(body)
        raise InvalidMessage, "message body is not a JSON object" unless parsed.is_a?(Hash)

        parsed
      rescue JSON::ParserError
        raise InvalidMessage, "message body is not valid JSON"
      end

      # The dedupe value for one message: the `dedupe_key` template filled in, else the FIFO
      # MessageDeduplicationId, else the message id. Raises InvalidMessage when the template
      # names something the message does not carry.
      sig do
        params(message: T.untyped, message_id: String, attributes: T::Hash[String, String],
               message_attributes: T::Hash[String, String]).returns(String)
      end
      def dedupe_value(message:, message_id:, attributes:, message_attributes:)
        template = dedupe_key
        return attributes["MessageDeduplicationId"] || message_id if template.nil?

        template.gsub(PLACEHOLDER) do
          ref = T.must(Regexp.last_match(1)).strip
          scalar(lookup(ref, message, message_id, message_attributes), ref)
        end
      end

      private

      sig do
        params(ref: String, message: T.untyped, message_id: String, message_attributes: T::Hash[String, String])
          .returns(T.untyped)
      end
      def lookup(ref, message, message_id, message_attributes)
        return message_id if ref == "message_id"
        return message_attributes[ref.delete_prefix("message_attributes.")] if ref.start_with?("message_attributes.")

        ref.split(".").drop(1).reduce(message) { |node, key| node.is_a?(Hash) ? node[key] : nil }
      end

      sig { params(value: T.untyped, ref: String).returns(String) }
      def scalar(value, ref)
        text = value.is_a?(String) || value.is_a?(Integer) ? value.to_s : ""
        raise InvalidMessage, "dedupe_key references #{ref}, which the message does not carry" if text.empty?

        text
      end
    end
  end
end

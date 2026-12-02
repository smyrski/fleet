# typed: strict
# frozen_string_literal: true

require "aws-sdk-sqs"
require "sorbet-runtime"
require "fleet/aws_credentials"
require "fleet/schema/queue_trigger"
require "fleet/control/queue_source"

module Fleet
  module Control
    module QueueSources
      # Amazon SQS through aws-sdk-sqs (design §7.5). The client signs with Fleet's own AWS
      # credential chain (Fleet::AwsCredentials: static keys, IRSA web identity, container
      # credentials; never the instance metadata service), the same chain the brain uses
      # for Bedrock. Requests go to the queue URL's host (the SDK's QueueUrls plugin), and
      # the signing region comes from an `sqs.<region>.amazonaws.com` host, else
      # AWS_REGION, else us-east-1.
      class Sqs
        extend T::Sig
        include QueueSource

        DEFAULT_REGION = "us-east-1"

        class Error < StandardError; end

        # Adapts an AwsCredentials::Source to the SDK's credential provider interface; the
        # Source refreshes ahead of expiry, so every request signs with current credentials.
        class SdkCredentials
          extend T::Sig
          include Aws::CredentialProvider

          sig { params(source: AwsCredentials::Source).void }
          def initialize(source)
            @source = source
          end

          sig { returns(Aws::Credentials) }
          def credentials
            current = @source.credentials
            Aws::Credentials.new(current.access_key_id, current.secret_access_key, current.session_token)
          end

          sig { returns(T::Boolean) }
          def set?
            credentials.set?
          end
        end

        sig do
          params(trigger: Schema::QueueTrigger, credentials: T.nilable(AwsCredentials::Source),
                 env: T::Hash[String, T.nilable(String)]).returns(Sqs)
        end
        def self.build(trigger, credentials:, env:)
          if credentials.nil?
            raise Error, "queue triggers need AWS credentials: IRSA (AWS_ROLE_ARN, AWS_WEB_IDENTITY_TOKEN_FILE), " \
                         "container credentials, or static keys"
          end

          region = trigger.region || AwsCredentials.region(env) || DEFAULT_REGION
          new(client: Aws::SQS::Client.new(region: region, credentials: SdkCredentials.new(credentials)),
              queue_url: trigger.queue)
        end

        sig { params(client: Aws::SQS::Client, queue_url: String).void }
        def initialize(client:, queue_url:)
          @client = client
          @queue_url = queue_url
        end

        sig do
          override.params(max: Integer, wait_seconds: Integer, visibility_seconds: Integer)
                  .returns(T::Array[ReceivedMessage])
        end
        def receive(max:, wait_seconds:, visibility_seconds:)
          response = @client.receive_message(queue_url: @queue_url, max_number_of_messages: max,
                                             wait_time_seconds: wait_seconds, visibility_timeout: visibility_seconds,
                                             message_system_attribute_names: ["All"], message_attribute_names: ["All"])
          response.messages.map do |m|
            ReceivedMessage.new(id: m.message_id, receipt: m.receipt_handle, body: m.body,
                                attributes: m.attributes.to_h, message_attributes: string_attributes(m))
          end
        end

        sig { override.params(message: ReceivedMessage).void }
        def delete(message)
          @client.delete_message(queue_url: @queue_url, receipt_handle: message.receipt)
        end

        sig do
          override.params(messages: T::Array[ReceivedMessage], seconds: Integer).returns(T::Array[ReceivedMessage])
        end
        def change_visibility(messages, seconds)
          return [] if messages.empty?

          entries = messages.each_with_index.map do |m, i|
            { id: i.to_s, receipt_handle: m.receipt, visibility_timeout: seconds }
          end
          failed = @client.change_message_visibility_batch(queue_url: @queue_url, entries: entries)
                          .failed.to_set { |f| Integer(f.id) }
          messages.each_with_index.reject { |_, i| failed.include?(i) }.map(&:first)
        end

        private

        # String and Number message attributes as text; Binary ones are left out.
        sig { params(message: T.untyped).returns(T::Hash[String, String]) }
        def string_attributes(message)
          message.message_attributes.to_h.filter_map do |name, value|
            text = value.string_value
            [name, text] unless text.nil?
          end.to_h
        end
      end
    end
  end
end

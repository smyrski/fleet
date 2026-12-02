# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module MCP
    module Aws
      # A call the server cannot answer: bad arguments, an upstream failure. Answered as a tool error.
      class Error < StandardError; end

      # An AWS API error, with AWS's error code (e.g. ThrottlingException).
      class ApiError < Error
        extend T::Sig

        sig { returns(String) }
        attr_reader :code

        sig { params(message: String, code: String).void }
        def initialize(message, code:)
          super(message)
          @code = code
        end
      end

      # The AWS services the server calls, and their SDK clients. The official service gems
      # (aws-sdk-cloudwatch, -ec2, ...) are required on the first call that needs one, never at
      # load time, so `require "fleet"` (the CLI) loads no AWS SDK.
      module Services
        extend T::Sig

        # One service: its gem and its SDK client class.
        class Service < T::Struct
          const :name, String
          const :gem_name, String
          # The SDK client class, read only after the gem is required.
          const :client, T.proc.returns(T.untyped)
        end

        # The leased STS keys a client signs with. Never printed.
        class Keys < T::Struct
          const :access_key_id, String
          const :secret_access_key, String
          const :session_token, String

          extend T::Sig

          sig { returns(String) }
          def inspect
            "#<Fleet::MCP::Aws::Services::Keys [REDACTED]>"
          end
          alias to_s inspect
        end

        # Builds a client: (service name, client options) => client. Specs pass one that adds
        # `stub_responses: true`.
        Connect = T.type_alias { T.proc.params(service: String, options: T::Hash[Symbol, T.untyped]).returns(T.untyped) }

        TABLE = T.let(
          [Service.new(name: "cloudwatch", gem_name: "aws-sdk-cloudwatch", client: -> { ::Aws::CloudWatch::Client }),
           Service.new(name: "cloudtrail", gem_name: "aws-sdk-cloudtrail", client: -> { ::Aws::CloudTrail::Client }),
           Service.new(name: "ec2", gem_name: "aws-sdk-ec2", client: -> { ::Aws::EC2::Client }),
           Service.new(name: "rds", gem_name: "aws-sdk-rds", client: -> { ::Aws::RDS::Client }),
           Service.new(name: "ecs", gem_name: "aws-sdk-ecs", client: -> { ::Aws::ECS::Client }),
           Service.new(name: "autoscaling", gem_name: "aws-sdk-autoscaling", client: -> { ::Aws::AutoScaling::Client }),
           Service.new(name: "elasticloadbalancingv2", gem_name: "aws-sdk-elasticloadbalancingv2",
                       client: -> { ::Aws::ElasticLoadBalancingV2::Client }),
           Service.new(name: "health", gem_name: "aws-sdk-health", client: -> { ::Aws::Health::Client }),
           Service.new(name: "sts", gem_name: "aws-sdk-core", client: -> { ::Aws::STS::Client })]
            .to_h { |s| [s.name, s] }.freeze,
          T::Hash[String, Service]
        )
        # What the generic `call` tool may name (STS is the server's own, for the caller's account).
        CALLABLE = T.let((TABLE.keys - ["sts"]).freeze, T::Array[String])
        # AWS Health has one endpoint, in us-east-1 (aws partition).
        HEALTH_REGION = "us-east-1"
        RETRY_LIMIT = 2
        OPEN_TIMEOUT = 5
        READ_TIMEOUT = 30

        DEFAULT_CONNECT = T.let(->(service, options) { client_class(service).new(**options) }, Connect)

        # The SDK client class for a service, requiring its gem on first use.
        sig { params(name: String).returns(T.untyped) }
        def self.client_class(name)
          service = TABLE.fetch(name) { raise Error, "unknown AWS service #{name} (one of #{CALLABLE.join(', ')})" }
          require service.gem_name
          service.client.call
        end

        # Client options: the leased keys, the region, an endpoint override when configured.
        # Shared config files and AWS_ENDPOINT_URL* never redirect a call.
        sig do
          params(region: String, keys: Keys, endpoint: T.nilable(String)).returns(T::Hash[Symbol, T.untyped])
        end
        def self.options(region:, keys:, endpoint:)
          require "aws-sdk-core"
          options = T.let({ region: region, retry_limit: RETRY_LIMIT, http_open_timeout: OPEN_TIMEOUT,
                            http_read_timeout: READ_TIMEOUT, ignore_configured_endpoint_urls: true,
                            credentials: ::Aws::Credentials.new(keys.access_key_id, keys.secret_access_key,
                                                                keys.session_token) },
                          T::Hash[Symbol, T.untyped])
          options[:endpoint] = endpoint unless endpoint.nil?
          options
        end

        # AWS's own error code. The SDK names an error after it with every character but
        # letters and digits dropped (EC2's InvalidInstanceID.NotFound becomes
        # InvalidInstanceIDNotFound), so the code is read back from an XML error body (EC2 and
        # the query protocol, where such codes occur) when it is the one the SDK saw.
        sig { params(error: T.untyped).returns(String) }
        def self.aws_code(error)
          code = error.code.to_s
          body = error.context&.http_response&.body_contents.to_s
          raw = body[%r{<Code>([^<]+)</Code>}, 1]
          raw.nil? || !raw.delete("^a-zA-Z0-9").casecmp?(code) ? code : raw
        end

        # Runs one API call, turning SDK errors into the server's (never with credentials:
        # AWS error messages carry none).
        sig { params(label: String, block: T.proc.returns(T.untyped)).returns(T.untyped) }
        def self.invoke(label, &block)
          require "aws-sdk-core" # the rescue clauses below name its classes
          block.call
        rescue ::Aws::Errors::ServiceError => e
          code = aws_code(e)
          raise ApiError.new("aws #{label}: #{code}: #{e.message}", code: code)
        rescue ::Seahorse::Client::NetworkingError => e
          raise Error, "aws #{label}: #{e.message}"
        end
      end
    end
  end
end

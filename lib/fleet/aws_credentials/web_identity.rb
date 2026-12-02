# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/aws_credentials/fetcher"

module Fleet
  module AwsCredentials
    # EKS IAM Roles for Service Accounts: the pod's projected service account token (re-read
    # on every fetch, because the kubelet rotates it) exchanged for role credentials with STS
    # AssumeRoleWithWebIdentity. The webhook sets AWS_ROLE_ARN and
    # AWS_WEB_IDENTITY_TOKEN_FILE on pods whose service account carries the
    # `eks.amazonaws.com/role-arn` annotation.
    #
    # STS goes through aws-sdk-core's own client (regional endpoint, retries, XML errors);
    # `endpoint` overrides it (AWS_ENDPOINT_URL_STS: a VPC endpoint, or the fake STS in
    # end-to-end tests). aws-sdk-core is required on the first fetch only, so loading Fleet
    # (the CLI included) never pulls it in.
    class WebIdentity
      extend T::Sig
      include Fetcher

      OPEN_TIMEOUT_SECONDS = 5
      READ_TIMEOUT_SECONDS = 10

      sig do
        params(role_arn: String, token_file: String, session_name: String, region: String,
               endpoint: T.nilable(String)).void
      end
      def initialize(role_arn:, token_file:, session_name:, region:, endpoint: nil)
        @role_arn = role_arn
        @token_file = token_file
        @session_name = session_name
        @region = region
        @endpoint = endpoint
        @sts = T.let(nil, T.untyped)
      end

      sig { returns(String) }
      attr_reader :role_arn, :session_name

      sig { override.returns(String) }
      def description = "web identity (role #{@role_arn}, token file #{@token_file})"

      sig { override.returns(Snapshot) }
      def fetch
        token = read_token
        response = sts.assume_role_with_web_identity(role_arn: @role_arn, role_session_name: @session_name,
                                                     web_identity_token: token)
        issued = response.credentials
        Snapshot.new(access_key_id: issued.access_key_id, secret_access_key: issued.secret_access_key,
                     session_token: issued.session_token, expires_at_ms: AwsCredentials.epoch_ms(issued.expiration))
      rescue Error
        raise
      rescue StandardError => e
        raise Error, "#{description}: STS AssumeRoleWithWebIdentity failed: #{e.class}: #{e.message}"
      end

      private

      sig { returns(String) }
      def read_token
        token = File.read(@token_file).strip
        raise Error, "#{description}: the token file is empty" if token.empty?

        token
      rescue SystemCallError => e
        raise Error, "#{description}: cannot read the token file: #{e.message}"
      end

      # AssumeRoleWithWebIdentity is unsigned, so the client has no credentials of its own
      # (aws-sdk-core's AssumeRoleWebIdentityCredentials builds its client the same way).
      sig { returns(T.untyped) }
      def sts
        @sts ||= begin
          require "aws-sdk-core"
          options = { region: @region, credentials: nil, http_open_timeout: OPEN_TIMEOUT_SECONDS,
                      http_read_timeout: READ_TIMEOUT_SECONDS }
          options[:endpoint] = @endpoint if @endpoint
          Aws::STS::Client.new(**options)
        end
      end
    end
  end
end

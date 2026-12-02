# typed: strict
# frozen_string_literal: true

require "ipaddr"
require "json"
require "net/http"
require "time"
require "uri"
require "sorbet-runtime"
require "fleet/aws_credentials/fetcher"

module Fleet
  module AwsCredentials
    # The container credentials endpoint: EKS Pod Identity (the agent at 169.254.170.23 with
    # AWS_CONTAINER_CREDENTIALS_FULL_URI and a token file) and ECS task roles
    # (AWS_CONTAINER_CREDENTIALS_RELATIVE_URI on 169.254.170.2). A GET that answers
    # `{AccessKeyId, SecretAccessKey, Token, Expiration}`.
    #
    # Like the AWS SDKs, a plain-http FULL_URI must point at loopback or one of the
    # container endpoints, so the authorization token is never sent across the network.
    class Container
      extend T::Sig
      include Fetcher

      ECS_HOST = "169.254.170.2"
      HTTP_HOSTS = T.let([IPAddr.new("127.0.0.0/8"), IPAddr.new("::1/128"), IPAddr.new("169.254.170.2/32"),
                          IPAddr.new("169.254.170.23/32"), IPAddr.new("fd00:ec2::23/128")].freeze, T::Array[IPAddr])
      OPEN_TIMEOUT_MS = 1_000
      READ_TIMEOUT_MS = 5_000

      sig { params(env: T::Hash[String, T.nilable(String)]).returns(T.nilable(Container)) }
      def self.from_env(env)
        full = AwsCredentials.present(env, "AWS_CONTAINER_CREDENTIALS_FULL_URI")
        relative = AwsCredentials.present(env, "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI")
        uri = full || (relative && "http://#{ECS_HOST}#{relative}")
        return nil if uri.nil?

        new(uri: uri, token: AwsCredentials.present(env, "AWS_CONTAINER_AUTHORIZATION_TOKEN"),
            token_file: AwsCredentials.present(env, "AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE"))
      end

      sig { params(uri: String, token: T.nilable(String), token_file: T.nilable(String)).void }
      def initialize(uri:, token: nil, token_file: nil)
        @uri = uri
        @token = token
        @token_file = token_file
      end

      sig { override.returns(String) }
      def description = "container credentials (#{@uri})"

      sig { override.returns(Snapshot) }
      def fetch
        snapshot(JSON.parse(get(endpoint)))
      rescue Error
        raise
      rescue StandardError => e
        raise Error, "#{description}: #{e.class}: #{e.message}"
      end

      private

      sig { returns(URI::HTTP) }
      def endpoint
        uri = URI.parse(@uri)
        raise Error, "#{description}: not an http(s) URL" unless uri.is_a?(URI::HTTP)
        return uri if uri.is_a?(URI::HTTPS) || allowed_http_host?(uri.hostname.to_s)

        raise Error, "#{description}: plain http is only allowed to loopback or the container credential endpoints"
      end

      sig { params(host: String).returns(T::Boolean) }
      def allowed_http_host?(host)
        return true if host == "localhost"

        address = IPAddr.new(host)
        HTTP_HOSTS.any? { |range| range.family == address.family && range.include?(address) }
      rescue IPAddr::InvalidAddressError
        false
      end

      sig { params(uri: URI::HTTP).returns(String) }
      def get(uri)
        request = Net::HTTP::Get.new(uri)
        token = authorization
        request["Authorization"] = token if token
        http = Net::HTTP.new(uri.hostname, uri.port)
        http.use_ssl = uri.is_a?(URI::HTTPS)
        http.open_timeout = Rational(OPEN_TIMEOUT_MS, 1000)
        http.read_timeout = Rational(READ_TIMEOUT_MS, 1000)
        response = http.request(request)
        raise Error, "#{description}: HTTP #{response.code}: #{response.body.to_s[0, 200]}" unless
          response.is_a?(Net::HTTPSuccess)

        response.body.to_s
      end

      # The token file wins over the inline token; Pod Identity rotates the file.
      sig { returns(T.nilable(String)) }
      def authorization
        file = @token_file
        return @token if file.nil?

        File.read(file).strip
      rescue SystemCallError => e
        raise Error, "#{description}: cannot read the authorization token file: #{e.message}"
      end

      sig { params(body: T.untyped).returns(Snapshot) }
      def snapshot(body)
        key = body.is_a?(Hash) ? body["AccessKeyId"] : nil
        secret = body.is_a?(Hash) ? body["SecretAccessKey"] : nil
        unless key.is_a?(String) && !key.empty? && secret.is_a?(String) && !secret.empty?
          raise Error, "#{description}: the response has no AccessKeyId and SecretAccessKey"
        end

        expiration = body["Expiration"]
        Snapshot.new(access_key_id: key, secret_access_key: secret, session_token: body["Token"],
                     expires_at_ms: expiration ? AwsCredentials.epoch_ms(Time.iso8601(expiration)) : nil)
      end
    end
  end
end

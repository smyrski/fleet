# typed: strict
# frozen_string_literal: true

require "base64"
require "json"
require "net/http"
require "uri"
require "sorbet-runtime"

module Fleet
  module MCP
    class Prometheus
      # The tenant and credentials of one call; never printed.
      class Auth < T::Struct
        const :tenant, T.nilable(String), default: nil
        const :token, T.nilable(String), default: nil
        const :username, T.nilable(String), default: nil
        const :password, T.nilable(String), default: nil

        extend T::Sig

        sig { returns(String) }
        def inspect
          "#<Fleet::MCP::Prometheus::Auth tenant=#{tenant} [REDACTED]>"
        end
        alias to_s inspect
      end

      # GETs on the HTTP API v1, with one call's tenant and credentials. Errors carry
      # Prometheus' own message (a PromQL parse error, a timeout) and never a credential.
      class Client
        extend T::Sig

        TIMEOUT = 30.0
        Params = T.type_alias { T::Array[[String, String]] }

        sig { params(url: String, default: Auth).void }
        def initialize(url, default)
          @base = T.let(URI.parse(url.chomp("/")), URI::Generic)
          @default = default
        end

        sig { params(path: String, params: Params, auth: T.nilable(Auth)).returns(T::Hash[String, T.untyped]) }
        def get(path, params, auth)
          uri = URI.parse("#{@base}#{path}")
          uri.query = URI.encode_www_form(params) unless params.empty?
          response = http(uri).request(request(uri, auth || @default))
          body = parse(response)
          return body if response.code.start_with?("2") && body.is_a?(Hash)

          raise Error, failure(response, body)
        rescue SystemCallError, IOError, Timeout::Error => e
          raise Error, "prometheus request failed: #{e.class}: #{e.message}"
        end

        private

        sig { params(response: Net::HTTPResponse).returns(T.untyped) }
        def parse(response)
          JSON.parse(response.body.to_s)
        rescue JSON::ParserError
          nil
        end

        # Prometheus' own error text (a PromQL parse error, a timeout), or the status and body.
        sig { params(response: Net::HTTPResponse, body: T.untyped).returns(String) }
        def failure(response, body)
          if body.is_a?(Hash) && body["error"]
            "prometheus #{body['errorType'] || 'error'} (HTTP #{response.code}): #{body['error']}"
          elsif response.code.start_with?("2")
            "prometheus returned a body that is not a JSON object"
          else
            "prometheus returned HTTP #{response.code}: #{response.body.to_s[0, 200]}"
          end
        end

        sig { params(uri: URI::Generic, auth: Auth).returns(Net::HTTP::Get) }
        def request(uri, auth)
          request = Net::HTTP::Get.new(uri)
          request["Accept"] = "application/json"
          tenant = auth.tenant
          request["X-Scope-OrgID"] = tenant unless tenant.nil?
          token = auth.token
          username = auth.username
          if !username.nil?
            request["Authorization"] = "Basic #{Base64.strict_encode64("#{username}:#{auth.password}")}"
          elsif !token.nil?
            request["Authorization"] = "Bearer #{token}"
          end
          request
        end

        sig { params(uri: URI::Generic).returns(Net::HTTP) }
        def http(uri)
          connection = Net::HTTP.new(uri.host.to_s, uri.port)
          connection.use_ssl = uri.scheme == "https"
          connection.open_timeout = TIMEOUT
          connection.read_timeout = TIMEOUT
          connection
        end
      end
    end
  end
end

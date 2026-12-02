# typed: strict
# frozen_string_literal: true

require "base64"
require "json"
require "net/http"
require "openssl"
require "uri"
require "sorbet-runtime"
require "fleet/mcp/kubernetes/resources"

module Fleet
  module MCP
    module Kubernetes
      # A Kubernetes API answer that is not 2xx. `status` is the HTTP status (404 for a
      # missing object, 409 for a failed precondition, 429 for an eviction a
      # PodDisruptionBudget blocks); the message carries the API's own reason and message.
      class ApiError < Error
        extend T::Sig

        sig { returns(Integer) }
        attr_reader :status

        sig { params(status: Integer, message: String).void }
        def initialize(status, message)
          super(message)
          @status = status
        end
      end

      # The Kubernetes API over HTTPS with one bearer token (the run's leased service account
      # token), verified against the cluster's CA. JSON in, JSON out; no kubectl, no client
      # library. The token is never printed.
      class Client
        extend T::Sig

        TIMEOUT = 30
        PATCH_TYPES = T.let({
          "merge" => "application/merge-patch+json",
          "strategic" => "application/strategic-merge-patch+json",
          "json" => "application/json-patch+json"
        }.freeze, T::Hash[String, String])
        VERBS = T.let({
          "GET" => Net::HTTP::Get, "POST" => Net::HTTP::Post, "PUT" => Net::HTTP::Put,
          "PATCH" => Net::HTTP::Patch, "DELETE" => Net::HTTP::Delete
        }.freeze, T::Hash[String, T.class_of(Net::HTTPRequest)])

        sig do
          params(server: String, token: String, ca_file: T.nilable(String), ca_data: T.nilable(String),
                 timeout: Integer).void
        end
        def initialize(server:, token:, ca_file: nil, ca_data: nil, timeout: TIMEOUT)
          @base = T.let(URI.parse(server.chomp("/")), URI::Generic)
          @token = token
          @ca_file = ca_file
          @ca_data = ca_data
          @timeout = timeout
        end

        sig { params(path: String, query: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def get(path, query = {})
          call("GET", path, query: query)
        end

        sig { params(path: String, body: T.untyped).returns(T::Hash[String, T.untyped]) }
        def post(path, body)
          call("POST", path, body: body)
        end

        sig { params(path: String, body: T.untyped).returns(T::Hash[String, T.untyped]) }
        def put(path, body)
          call("PUT", path, body: body)
        end

        sig { params(path: String, body: T.untyped, type: String).returns(T::Hash[String, T.untyped]) }
        def patch(path, body, type = "merge")
          content = PATCH_TYPES[type] || raise(Error, "unknown patch type #{type}")
          call("PATCH", path, body: body, content_type: content)
        end

        sig { params(path: String, body: T.untyped).returns(T::Hash[String, T.untyped]) }
        def delete(path, body = nil)
          call("DELETE", path, body: body)
        end

        # One API call. Errors carry the HTTP status and the API's Status message, never the
        # token; a body that is not a JSON object answers as {}.
        sig do
          params(verb: String, path: String, query: T::Hash[String, T.untyped], body: T.untyped,
                 content_type: String).returns(T::Hash[String, T.untyped])
        end
        def call(verb, path, query: {}, body: nil, content_type: "application/json")
          uri = URI.parse("#{@base}#{path}")
          compact = query.compact
          uri.query = URI.encode_www_form(compact) unless compact.empty?
          request = T.must(VERBS[verb]).new(uri)
          request["Accept"] = "application/json"
          request["Authorization"] = "Bearer #{@token}"
          unless body.nil?
            request["Content-Type"] = content_type
            request.body = JSON.generate(body)
          end
          response = connection(uri).request(request)
          parse(response, verb, path)
        rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError => e
          raise Error, "kubernetes API request failed: #{e.class}: #{e.message}"
        end

        sig { returns(String) }
        def inspect
          "#<Fleet::MCP::Kubernetes::Client server=#{@base} [REDACTED]>"
        end
        alias to_s inspect

        private

        sig { params(response: Net::HTTPResponse, verb: String, path: String).returns(T::Hash[String, T.untyped]) }
        def parse(response, verb, path)
          status = response.code.to_i
          body = begin
            JSON.parse(response.body.to_s)
          rescue JSON::ParserError
            nil
          end
          return body.is_a?(Hash) ? body : {} if status.between?(200, 299)

          message = body.is_a?(Hash) ? body["message"].to_s : response.body.to_s
          reason = body.is_a?(Hash) ? body["reason"] : nil
          raise ApiError.new(status, "kubernetes #{verb} #{path} returned HTTP #{status}" \
                                     "#{" #{reason}" if reason}: #{message[0, 300]}")
        end

        sig { params(uri: URI::Generic).returns(Net::HTTP) }
        def connection(uri)
          http = Net::HTTP.new(uri.host.to_s, uri.port)
          http.open_timeout = @timeout
          http.read_timeout = @timeout
          return http unless uri.scheme == "https"

          http.use_ssl = true
          http.verify_mode = OpenSSL::SSL::VERIFY_PEER
          ca_file = @ca_file
          ca_data = @ca_data
          http.ca_file = ca_file unless ca_file.nil?
          http.cert_store = store(ca_data) unless ca_data.nil?
          http
        end

        # A certificate store holding the CA bundle a kubeconfig's certificate-authority-data
        # carries (base64 PEM, one or more certificates).
        sig { params(data: String).returns(OpenSSL::X509::Store) }
        def store(data)
          pem = Base64.decode64(data)
          store = OpenSSL::X509::Store.new
          pem.scan(/-----BEGIN CERTIFICATE-----.+?-----END CERTIFICATE-----/m).each do |cert|
            store.add_cert(OpenSSL::X509::Certificate.new(cert))
          end
          store
        rescue OpenSSL::X509::CertificateError => e
          raise Error, "the cluster's CA is not a valid certificate: #{e.message}"
        end
      end
    end
  end
end

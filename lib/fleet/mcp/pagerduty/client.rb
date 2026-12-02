# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "sorbet-runtime"

module Fleet
  module MCP
    module Pagerduty
      # Thin client for the PagerDuty REST API v2 (no SDK gem). Every request carries
      # `Authorization: Token token=<token>` and the v2 Accept header; a write also carries
      # `From: <email>`, the PagerDuty user the change is attributed to (the write
      # credential's `from` key). The token never appears in errors, logs or `inspect`.
      class Client
        extend T::Sig

        API = "https://api.pagerduty.com"
        ACCEPT = "application/vnd.pagerduty+json;version=2"
        TIMEOUT = 30

        class Error < StandardError
          extend T::Sig

          sig { returns(T.nilable(Integer)) }
          attr_reader :status

          sig { params(message: String, status: T.nilable(Integer)).void }
          def initialize(message, status: nil)
            super(message)
            @status = status
          end
        end

        Params = T.type_alias { T::Array[[String, String]] }

        sig { params(token: String, api: String, from: T.nilable(String)).void }
        def initialize(token:, api: API, from: nil)
          @token = token
          @api = T.let(api.chomp("/"), String)
          @from = from
        end

        sig { returns(String) }
        def inspect
          "#<Fleet::MCP::Pagerduty::Client api=#{@api} [REDACTED]>"
        end
        alias to_s inspect

        sig { params(path: String, params: Params).returns(T::Hash[String, T.untyped]) }
        def get(path, params = [])
          request(Net::HTTP::Get, path, params, nil)
        end

        sig { params(path: String, body: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def post(path, body)
          request(Net::HTTP::Post, path, [], body)
        end

        sig { params(path: String, body: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def put(path, body)
          request(Net::HTTP::Put, path, [], body)
        end

        private

        sig do
          params(verb: T.class_of(Net::HTTPRequest), path: String, params: Params,
                 body: T.nilable(T::Hash[String, T.untyped])).returns(T::Hash[String, T.untyped])
        end
        def request(verb, path, params, body)
          uri = URI.parse("#{@api}#{path}")
          uri.query = URI.encode_www_form(params) unless params.empty?
          response = connection(uri).request(build(verb, uri, body))
          parse(response, path)
        rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError => e
          raise Error, "pagerduty request failed: #{e.class}: #{e.message}"
        end

        sig do
          params(verb: T.class_of(Net::HTTPRequest), uri: URI::Generic,
                 body: T.nilable(T::Hash[String, T.untyped])).returns(Net::HTTPRequest)
        end
        def build(verb, uri, body)
          request = verb.new(uri)
          request["Accept"] = ACCEPT
          request["Authorization"] = "Token token=#{@token}"
          unless body.nil?
            from = @from
            raise Error, "pagerduty writes need a From email; the write credential has no `from` key" if from.nil?

            request["From"] = from
            request["Content-Type"] = "application/json"
            request.body = JSON.generate(body)
          end
          request
        end

        sig { params(response: Net::HTTPResponse, path: String).returns(T::Hash[String, T.untyped]) }
        def parse(response, path)
          code = response.code.to_i
          text = response.body.to_s
          raise Error.new("pagerduty #{path} returned HTTP #{code}: #{reason(text)}", status: code) unless
            code.between?(200, 299)

          parsed = text.empty? ? {} : JSON.parse(text)
          raise Error, "pagerduty #{path} returned a non-object body" unless parsed.is_a?(Hash)

          parsed
        rescue JSON::ParserError => e
          raise Error, "pagerduty #{path} returned invalid JSON: #{e.message[0, 100]}"
        end

        # PagerDuty's error object: {"error": {"message", "code", "errors": [...]}}.
        sig { params(text: String).returns(String) }
        def reason(text)
          parsed = begin
            JSON.parse(text)
          rescue JSON::ParserError
            nil
          end
          error = parsed.is_a?(Hash) ? parsed["error"] : nil
          return text[0, 200].to_s unless error.is_a?(Hash)

          [error["message"], *Array(error["errors"])].compact.join(": ")[0, 300].to_s
        end

        sig { params(uri: URI::Generic).returns(Net::HTTP) }
        def connection(uri)
          http = Net::HTTP.new(uri.host.to_s, uri.port)
          http.use_ssl = uri.scheme == "https"
          http.open_timeout = TIMEOUT
          http.read_timeout = TIMEOUT
          http
        end
      end
    end
  end
end

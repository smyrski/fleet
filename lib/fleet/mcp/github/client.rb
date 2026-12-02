# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "sorbet-runtime"

module Fleet
  module MCP
    module Github
      # A failed or refused call; the server answers it as a tool error.
      class Error < StandardError; end

      # Thin client for the GitHub REST API (no SDK gem), with one installation token. Every
      # request carries `Authorization: Bearer <token>`, the v3 Accept header and the pinned
      # API version. The token never appears in errors, logs or `inspect`. A response is the
      # parsed JSON (an object or an array); 204 is an empty object.
      class Client
        extend T::Sig

        API = "https://api.github.com"
        ACCEPT = "application/vnd.github+json"
        VERSION = "2022-11-28"
        TIMEOUT = 30
        VERBS = T.let({ "GET" => Net::HTTP::Get, "POST" => Net::HTTP::Post, "PATCH" => Net::HTTP::Patch,
                        "PUT" => Net::HTTP::Put, "DELETE" => Net::HTTP::Delete }.freeze,
                      T::Hash[String, T.class_of(Net::HTTPRequest)])

        # An answer GitHub gave with a status outside 2xx.
        class Failed < Error
          extend T::Sig

          sig { returns(Integer) }
          attr_reader :status

          sig { params(message: String, status: Integer).void }
          def initialize(message, status:)
            super(message)
            @status = status
          end
        end

        Params = T.type_alias { T::Hash[String, T.untyped] }

        sig { params(token: String, api: String).void }
        def initialize(token:, api: API)
          @token = token
          @api = T.let(api.chomp("/"), String)
        end

        sig { returns(String) }
        def inspect
          "#<Fleet::MCP::Github::Client api=#{@api} [REDACTED]>"
        end
        alias to_s inspect

        sig { params(path: String, params: Params, accept: T.nilable(String)).returns(T.untyped) }
        def get(path, params = {}, accept: nil)
          request("GET", path, params: params, accept: accept)
        end

        sig { params(path: String, body: T.untyped).returns(T.untyped) }
        def post(path, body)
          request("POST", path, body: body)
        end

        sig { params(path: String, body: T.untyped).returns(T.untyped) }
        def put(path, body)
          request("PUT", path, body: body)
        end

        # Any method, for the generic `request` tool.
        sig do
          params(method: String, path: String, params: Params, body: T.untyped, accept: T.nilable(String))
            .returns(T.untyped)
        end
        def request(method, path, params: {}, body: nil, accept: nil)
          uri = URI.parse("#{@api}#{path}")
          query = params.compact.map { |k, v| [k, v.to_s] }
          uri.query = URI.encode_www_form(query) unless query.empty?
          response = connection(uri).request(build(VERBS.fetch(method), uri, body, accept))
          parse(response, method, path)
        rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError => e
          raise Error, "github #{method} #{path} failed: #{e.class}"
        end

        private

        sig do
          params(verb: T.class_of(Net::HTTPRequest), uri: URI::Generic, body: T.untyped,
                 accept: T.nilable(String)).returns(Net::HTTPRequest)
        end
        def build(verb, uri, body, accept)
          request = verb.new(uri)
          request["Accept"] = accept || ACCEPT
          request["Authorization"] = "Bearer #{@token}"
          request["X-GitHub-Api-Version"] = VERSION
          request["User-Agent"] = "fleet"
          unless body.nil?
            request["Content-Type"] = "application/json"
            request.body = JSON.generate(body)
          end
          request
        end

        sig { params(response: Net::HTTPResponse, method: String, path: String).returns(T.untyped) }
        def parse(response, method, path)
          code = response.code.to_i
          text = response.body.to_s
          unless code.between?(200, 299)
            raise Failed.new("github #{method} #{path} returned HTTP #{code}: #{reason(text)}", status: code)
          end

          text.strip.empty? ? {} : JSON.parse(text)
        rescue JSON::ParserError
          raise Error, "github #{method} #{path} returned a body that is not JSON"
        end

        # GitHub's error object: {"message", "errors": [{"message"|"code", ...}]}.
        sig { params(text: String).returns(String) }
        def reason(text)
          parsed = begin
            JSON.parse(text)
          rescue JSON::ParserError
            nil
          end
          return text[0, 200].to_s unless parsed.is_a?(Hash)

          details = Array(parsed["errors"]).map { |e| e.is_a?(Hash) ? e["message"] || e["code"] : e }
          [parsed["message"], *details].compact.join(": ")[0, 300].to_s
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

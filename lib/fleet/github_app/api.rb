# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "sorbet-runtime"

module Fleet
  module GithubApp
    # The three GitHub REST calls the broker makes (design §10, GitHub engine): find the
    # app's installation on a repository, mint an installation token narrowed to named
    # repositories and permissions, and revoke a token. Errors carry the status only, never
    # a response body.
    class Api
      extend T::Sig

      class Error < StandardError; end

      # A minted installation token, as GitHub reports its scope.
      class Token < T::Struct
        const :token, String
        const :expires_at, String
        const :permissions, T::Hash[String, String]
        const :repositories, T::Array[String] # names, without the owner

        extend T::Sig

        sig { returns(String) }
        def inspect
          "#<Fleet::GithubApp::Api::Token expires_at=#{expires_at} token=[REDACTED]>"
        end
        alias to_s inspect
      end

      TIMEOUT_SECONDS = 10
      ACCEPT = "application/vnd.github+json"
      VERSION = "2022-11-28"

      sig { params(url: String).void }
      def initialize(url:)
        @base = T.let(URI.parse(url.chomp("/")), URI::Generic)
      end

      # The id of the app's installation on `owner/repo`.
      sig { params(jwt: String, owner: String, repo: String).returns(Integer) }
      def installation_id(jwt, owner, repo)
        body = request(Net::HTTP::Get, "/repos/#{owner}/#{repo}/installation", "Bearer #{jwt}", nil, expect: 200)
        id = body["id"]
        raise Error, "GitHub returned no installation id for #{owner}/#{repo}" unless id.is_a?(Integer)

        id
      end

      sig do
        params(jwt: String, installation_id: Integer, repositories: T::Array[String],
               permissions: T::Hash[String, String]).returns(Token)
      end
      def create_token(jwt, installation_id, repositories:, permissions:)
        body = request(Net::HTTP::Post, "/app/installations/#{installation_id}/access_tokens", "Bearer #{jwt}",
                       { "repositories" => repositories, "permissions" => permissions }, expect: 201)
        token = body["token"].to_s
        raise Error, "GitHub returned no token for installation #{installation_id}" if token.empty?

        Token.new(token: token, expires_at: body["expires_at"].to_s,
                  permissions: (body["permissions"] || {}).transform_values(&:to_s),
                  repositories: Array(body["repositories"]).map { |r| r["name"].to_s })
      end

      # Revokes an installation token. A token GitHub no longer accepts (401) is already
      # revoked or expired.
      sig { params(token: String).returns(T::Boolean) }
      def revoke(token)
        request(Net::HTTP::Delete, "/installation/token", "token #{token}", nil, expect: 204)
        true
      rescue Error => e
        raise unless e.message.include?("HTTP 401")

        true
      end

      private

      sig do
        params(verb: T.class_of(Net::HTTPRequest), path: String, authorization: String,
               body: T.nilable(T::Hash[String, T.untyped]), expect: Integer).returns(T::Hash[String, T.untyped])
      end
      def request(verb, path, authorization, body, expect:)
        uri = URI.parse("#{@base}#{path}")
        req = verb.new(uri)
        req["Authorization"] = authorization
        req["Accept"] = ACCEPT
        req["X-GitHub-Api-Version"] = VERSION
        req["User-Agent"] = "fleet"
        unless body.nil?
          req["Content-Type"] = "application/json"
          req.body = JSON.generate(body)
        end
        response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: TIMEOUT_SECONDS,
                                                       read_timeout: TIMEOUT_SECONDS) { |http| http.request(req) }
        raise Error, "GitHub #{req.method} #{path} failed with HTTP #{response.code}" unless
          response.code.to_i == expect

        parse(response.body.to_s)
      rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError => e
        raise Error, "GitHub request to #{path} failed: #{e.class}"
      end

      sig { params(text: String).returns(T::Hash[String, T.untyped]) }
      def parse(text)
        return {} if text.strip.empty?

        parsed = JSON.parse(text)
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError
        raise Error, "GitHub returned a body that is not JSON"
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "base64"
require "json"
require "openssl"
require "sorbet-runtime"

module Fleet
  module GithubApp
    # The GitHub App's own JSON Web Token (RS256), which authenticates the app to the
    # `/app/...` endpoints that mint installation tokens. GitHub accepts at most ten minutes
    # of lifetime and recommends backdating `iat` a minute for clock drift. Plain OpenSSL:
    # one signature does not justify a JWT gem.
    module Jwt
      extend T::Sig

      BACKDATE_SECONDS = 60
      LIFETIME_SECONDS = 540

      sig { params(app_id: String, key: OpenSSL::PKey::RSA, now_ms: Integer).returns(String) }
      def self.encode(app_id:, key:, now_ms:)
        now = now_ms / 1000
        header = { "alg" => "RS256", "typ" => "JWT" }
        payload = { "iat" => now - BACKDATE_SECONDS, "exp" => now + LIFETIME_SECONDS, "iss" => app_id }
        signing_input = [header, payload].map { |part| encode64(JSON.generate(part)) }.join(".")
        "#{signing_input}.#{encode64(key.sign(OpenSSL::Digest.new('SHA256'), signing_input))}"
      end

      # The claims of `token` when `public_key` signed it and it is unexpired at `now_ms`,
      # else nil. The fake GitHub API (Fleet::Testing::FakeGithub) checks the app with it.
      sig do
        params(token: String, public_key: OpenSSL::PKey::RSA, now_ms: Integer)
          .returns(T.nilable(T::Hash[String, T.untyped]))
      end
      def self.verify(token, public_key:, now_ms:)
        header, payload, signature = token.split(".", 3)
        return nil if header.nil? || payload.nil? || signature.nil?
        return nil unless public_key.verify(OpenSSL::Digest.new("SHA256"), decode64(signature), "#{header}.#{payload}")

        claims = JSON.parse(decode64(payload))
        now = now_ms / 1000
        claims.is_a?(Hash) && claims["iat"].to_i <= now && now < claims["exp"].to_i ? claims : nil
      rescue ArgumentError, JSON::ParserError, OpenSSL::PKey::PKeyError
        nil
      end

      sig { params(bytes: String).returns(String) }
      def self.encode64(bytes)
        Base64.urlsafe_encode64(bytes, padding: false)
      end

      sig { params(text: String).returns(String) }
      def self.decode64(text)
        Base64.urlsafe_decode64(text)
      end
    end
  end
end

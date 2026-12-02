# typed: strict
# frozen_string_literal: true

require "openssl"
require "rack/utils"
require "fleet/appa_identity"
require "fleet/contracts"
require "fleet/gateway/pagerduty"

module Fleet
  module Gateway
    # Source authentication (design §7.3 step 1). Each source has one shared secret, used
    # either as a bearer token or as the HMAC-SHA256 key over the raw request body. Both
    # comparisons are constant-time; a source with no configured secret never authenticates.
    class Auth
      extend T::Sig

      SIGNATURE_HEADER = "X-Fleet-Signature"
      SIGNATURE_PREFIX = "sha256="

      sig { params(secrets: T::Hash[String, String]).void }
      def initialize(secrets:)
        @secrets = secrets
      end

      METHODS = %i[bearer hmac].freeze

      # `authorization` is the Authorization header, `signature` the X-Fleet-Signature header;
      # `methods` lists which of :bearer and :hmac the endpoint accepts.
      sig do
        params(source: String, authorization: T.nilable(String), signature: T.nilable(String), body: String,
               methods: T::Array[Symbol]).returns(T::Boolean)
      end
      def authorized?(source, authorization:, signature:, body:, methods: METHODS)
        secret = @secrets[source]
        return false if secret.nil?
        return true if methods.include?(:bearer) && bearer_matches?(authorization, secret)

        methods.include?(:hmac) && signature_matches?(signature, body, secret)
      end

      # True when the X-PagerDuty-Signature header signs `body` with the agent's own
      # PagerDuty subscription secret (`pagerduty:<team>/<agent>`), or, when the agent has
      # none, with the shared `pagerduty` secret (design §7.6).
      sig { params(agent: Contracts::AgentRef, signature: T.nilable(String), body: String).returns(T::Boolean) }
      def pagerduty_signed?(agent, signature:, body:)
        secret = @secrets[Pagerduty.secret_key(agent)] || @secrets[Pagerduty::SOURCE]
        Pagerduty.signed?(signature, body, secret)
      end

      # The run named by a per-run bearer token signed with the source's secret
      # (Fleet::AppaIdentity.run_token), or nil.
      sig { params(source: String, authorization: T.nilable(String)).returns(T.nilable(String)) }
      def run_from_bearer(source, authorization)
        secret = @secrets[source]
        scheme, token = authorization.to_s.split(" ", 2)
        return nil if secret.nil? || !scheme&.casecmp?("bearer") || token.nil?

        AppaIdentity.run_from_token(secret, token.strip)
      end

      sig { params(body: String, secret: String).returns(String) }
      def self.sign(body, secret)
        SIGNATURE_PREFIX + OpenSSL::HMAC.hexdigest("SHA256", secret, body)
      end

      private

      sig { params(authorization: T.nilable(String), secret: String).returns(T::Boolean) }
      def bearer_matches?(authorization, secret)
        return false if authorization.nil?

        scheme, token = authorization.split(" ", 2)
        return false unless scheme&.casecmp?("bearer") && token

        Rack::Utils.secure_compare(token.strip, secret)
      end

      sig { params(signature: T.nilable(String), body: String, secret: String).returns(T::Boolean) }
      def signature_matches?(signature, body, secret)
        return false if signature.nil? || !signature.start_with?(SIGNATURE_PREFIX)

        Rack::Utils.secure_compare(signature.strip, self.class.sign(body, secret))
      end
    end
  end
end

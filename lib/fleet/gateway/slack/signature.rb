# typed: strict
# frozen_string_literal: true

require "openssl"
require "rack/utils"

module Fleet
  module Gateway
    module Slack
      # Slack request signing (v0): `X-Slack-Signature` is `v0=` + HMAC-SHA256 over
      # `v0:<timestamp>:<body>` with the app's signing secret. Requests older than the
      # replay window are refused even with a valid signature.
      module Signature
        extend T::Sig

        VERSION = "v0"
        REPLAY_WINDOW_SECONDS = 300

        sig { params(secret: String, timestamp: String, body: String).returns(String) }
        def self.sign(secret:, timestamp:, body:)
          "#{VERSION}=#{OpenSSL::HMAC.hexdigest('SHA256', secret, "#{VERSION}:#{timestamp}:#{body}")}"
        end

        sig do
          params(secret: T.nilable(String), timestamp: T.nilable(String), signature: T.nilable(String), body: String,
                 now: Integer).returns(T::Boolean)
        end
        def self.valid?(secret:, timestamp:, signature:, body:, now:)
          return false if secret.nil? || secret.empty? || timestamp.nil? || signature.nil?
          return false unless timestamp.match?(/\A\d+\z/) && (now - timestamp.to_i).abs <= REPLAY_WINDOW_SECONDS

          Rack::Utils.secure_compare(signature.strip, sign(secret: secret, timestamp: timestamp, body: body))
        end
      end
    end
  end
end

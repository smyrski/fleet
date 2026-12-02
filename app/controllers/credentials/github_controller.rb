# typed: strict
# frozen_string_literal: true

module Credentials
  # POST /credentials/github — the GitHub App broker (design §10, GitHub engine). A run's
  # sandbox sends its Vault run token in X-Vault-Token and `{"credential": "<name>"}`; the
  # answer is `{"token", "expires_at", "ttl_seconds", "host"}` for that github credential of
  # the run's plan (Fleet::GithubApp::Broker). The token travels only in this response body.
  # 401 for a token that is not a live run token, 403 for a credential the run does not
  # bind, 503 when no app is configured, 502 when GitHub fails.
  class GithubController < Gateway::BaseController
    extend T::Sig

    TOKEN_HEADER = "X-Vault-Token"

    class << self
      extend T::Sig

      # The broker, built once from the environment; specs replace it.
      sig { returns(T.nilable(Fleet::GithubApp::Broker)) }
      def broker
        @broker ||= T.let(Fleet::GithubApp.broker(env: ENV.to_h, store: Fleet::Gateway::Runtime.store),
                          T.nilable(Fleet::GithubApp::Broker))
      end

      sig { params(broker: T.nilable(Fleet::GithubApp::Broker)).void }
      attr_writer :broker
    end

    sig { void }
    def create
      broker = self.class.broker
      raise Fleet::Gateway::HttpError.new(503, "no GitHub App is configured") if broker.nil?

      credential = parse_object(raw_body)["credential"]
      raise Fleet::Gateway::HttpError.new(400, "credential must be a string") unless credential.is_a?(String)

      issued = broker.issue(run_token: request.headers[TOKEN_HEADER].to_s, credential: credential)
      render json: { token: issued.token, expires_at: issued.expires_at, ttl_seconds: issued.ttl_seconds,
                     host: issued.host }, status: :ok
    rescue Fleet::GithubApp::Broker::Unauthenticated
      raise Fleet::Gateway::HttpError.new(401, "unauthorized")
    rescue Fleet::GithubApp::Broker::Denied => e
      raise Fleet::Gateway::HttpError.new(403, e.message)
    rescue Fleet::GithubApp::Broker::Error, Fleet::GithubApp::Api::Error => e
      raise Fleet::Gateway::HttpError.new(502, e.message)
    end
  end
end

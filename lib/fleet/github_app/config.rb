# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module GithubApp
    # Where the platform's GitHub App lives (design §10, GitHub engine). The broker (in the
    # control plane's HTTP process) mints with the app; control's run teardown only revokes,
    # so it needs the API and the records path but not the app.
    #
    #   FLEET_GITHUB_APP_ID          the app's id (the JWT issuer)
    #   FLEET_GITHUB_APP_KEY         kv path (<mount>/<path>) of the app's PEM, under key private_key
    #   FLEET_GITHUB_API_URL         default https://api.github.com
    #   FLEET_GITHUB_HOST            the git host the token is for, default github.com
    #   FLEET_GITHUB_TOKEN_RECORDS   kv path the minted tokens are recorded under, default
    #                                secret/fleet/github-tokens
    class Config < T::Struct
      extend T::Sig

      DEFAULT_API_URL = "https://api.github.com"
      DEFAULT_HOST = "github.com"
      DEFAULT_RECORDS = "secret/fleet/github-tokens"

      const :app_id, T.nilable(String), default: nil
      const :key_path, T.nilable(String), default: nil
      const :api_url, String, default: DEFAULT_API_URL
      const :host, String, default: DEFAULT_HOST
      const :records_path, String, default: DEFAULT_RECORDS

      sig { params(env: T::Hash[String, T.nilable(String)]).returns(Config) }
      def self.from_env(env)
        new(app_id: env["FLEET_GITHUB_APP_ID"], key_path: env["FLEET_GITHUB_APP_KEY"],
            api_url: env["FLEET_GITHUB_API_URL"] || DEFAULT_API_URL, host: env["FLEET_GITHUB_HOST"] || DEFAULT_HOST,
            records_path: env["FLEET_GITHUB_TOKEN_RECORDS"] || DEFAULT_RECORDS)
      end

      # Whether an app is configured; without one nothing is minted and nothing needs revoking.
      sig { returns(T::Boolean) }
      def app?
        !app_id.nil? && !key_path.nil?
      end
    end
  end
end

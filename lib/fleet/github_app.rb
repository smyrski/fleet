# typed: strict
# frozen_string_literal: true

require "vault"
require "sorbet-runtime"
require "fleet/registry"
require "fleet/github_app/api"
require "fleet/github_app/broker"
require "fleet/github_app/config"
require "fleet/github_app/token_records"

module Fleet
  # GitHub credentials (design §10, GitHub engine): installation tokens of the platform's
  # GitHub App, minted per run by the control plane's broker (POST /credentials/github) and
  # revoked when the run's credentials end (Control::Vault#revoke_run). Both sides are built
  # from the same FLEET_GITHUB_* environment (Config) and the process's Vault token.
  module GithubApp
    extend T::Sig

    BROKER_PATH = "/credentials/github"

    # The broker, or nil when no app or no Vault is configured.
    sig { params(env: T::Hash[String, T.nilable(String)], store: Registry::Store).returns(T.nilable(Broker)) }
    def self.broker(env:, store:)
      config = Config.from_env(env)
      address = env["VAULT_ADDR"]
      token = env["VAULT_TOKEN"]
      return nil unless config.app? && address && token

      vault = ::Vault::Client.new(address: address, token: token)
      api = Api.new(url: config.api_url)
      Broker.new(config: config, vault_address: address, vault: vault, store: store, api: api,
                 records: TokenRecords.new(vault: vault, api: api, path: config.records_path))
    end

    # The records control revokes at run end, or nil when no app is configured.
    sig do
      params(env: T::Hash[String, T.nilable(String)], address: String, token: String).returns(T.nilable(TokenRecords))
    end
    def self.records(env:, address:, token:)
      config = Config.from_env(env)
      return nil unless config.app?

      TokenRecords.new(vault: ::Vault::Client.new(address: address, token: token), api: Api.new(url: config.api_url),
                       path: config.records_path)
    end
  end
end

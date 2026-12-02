# typed: false
# frozen_string_literal: true

require "openssl"
require "vault"
require "fleet/testing/fake_github"
require_relative "fake_slack_server"
require_relative "../../support/fake_github_api"

module E2E
  # The platform's GitHub App in the stack (design §10, GitHub engine): the fake GitHub API
  # (Fleet::Testing::FakeGithub) serves from the spec process with an installation for
  # INSTALLATION_OWNER, and the gateway's broker and the control worker get FLEET_GITHUB_*
  # pointing at it. The app's private key is generated per stack and, with dev Vault, written
  # where FLEET_GITHUB_APP_KEY says, as on a real cluster; without Vault the broker answers 503.
  # The same server answers the github tool service's REST calls (FakeGithubApi, `api`).
  module GithubApp
    APP_ID = "424242"
    INSTALLATION_OWNER = "e2e-org"
    INSTALLATION_ID = 9001
    KEY_PATH = "secret/fleet/e2e/github-app"

    def self.key = @key ||= OpenSSL::PKey::RSA.new(2048)
    def self.port = @port ||= Integer(ENV["FLEET_E2E_FAKE_GITHUB_PORT"] || E2E.free_port)
    def self.url = "http://127.0.0.1:#{port}"

    def self.env
      { "FLEET_GITHUB_APP_ID" => APP_ID, "FLEET_GITHUB_APP_KEY" => KEY_PATH, "FLEET_GITHUB_API_URL" => url }
    end

    # Starts the fake GitHub API and, with Vault, stores the app's key. Returns the server.
    def self.start(stack)
      if stack.vault?
        vault = Vault::Client.new(address: stack.vault_url, token: "root")
        vault.logical.write("secret/data/fleet/e2e/github-app", data: { "private_key" => key.to_pem })
      end
      FakeSlackServer.start(port: port, log_path: File.join(stack.log_dir, "fake-github.log"),
                            app: Router.new, name: "the fake GitHub API")
    end

    def self.app
      @app ||= Fleet::Testing::FakeGithub::App.new(public_key: key.public_key, app_id: APP_ID,
                                                   installations: { INSTALLATION_OWNER => INSTALLATION_ID })
    end

    # The repositories the github tool service reads and changes (spec/support/fake_github_api.rb),
    # open only to installation tokens the fake app issued and still holds live, within their
    # repositories and permissions. Fresh per `reset_api`.
    def self.api = @api ||= new_api
    def self.reset_api = @api = new_api

    def self.new_api
      FakeGithubApi.new(owner: INSTALLATION_OWNER, authorize: ->(authorization) { app.scope_of(authorization) })
    end

    # One server for both: the app's endpoints (installation lookup, token minting and
    # revocation, the fake's control endpoints) go to the app, the rest to the REST fake.
    class Router
      APP_PATHS = %r{\A/(?:app/|_fake/|installation/|repos/[^/]+/[^/]+/installation\z)}

      def call(env)
        APP_PATHS.match?(env["PATH_INFO"].to_s) ? GithubApp.app.call(env) : GithubApp.api.call(env)
      end
    end
  end
end

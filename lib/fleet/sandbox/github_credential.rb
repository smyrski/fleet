# typed: strict
# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/sandbox/credential_engines"

module Fleet
  module Sandbox
    module CredentialEngines
      # A github credential (design §10, GitHub engine). GitHub App installation tokens are
      # not Vault leases, so the sandbox asks the control plane's broker for one, by name,
      # proving its run with its Vault run token (Fleet::GithubApp::Broker). The broker scopes
      # the token to the credential's repos and permissions from the run's plan; the request
      # carries the name only.
      #
      # Rendered for `gh` (GH_TOKEN, and GH_HOST + GH_ENTERPRISE_TOKEN for a GitHub Enterprise
      # host), for tools that read GITHUB_TOKEN, and for git over HTTPS: a credential helper
      # for that host only, configured through GIT_CONFIG_COUNT (git 2.31+) so no file is
      # written and the token is read from the environment when git asks, never put in argv.
      # A catalog server's inject variable gets the token.
      class Github
        extend T::Sig

        TIMEOUT_SECONDS = 15
        PUBLIC_HOST = "github.com"
        HELPER = "!f() { test \"$1\" = get && echo username=x-access-token && echo \"password=$GH_TOKEN\"; }; f"

        sig { params(broker_url: T.nilable(String), run_token: String).void }
        def initialize(broker_url, run_token)
          @broker_url = broker_url
          @run_token = run_token
        end

        sig { params(spec: Contracts::CredentialSpec).returns(Rendered) }
        def render(spec)
          answer = issue(spec)
          token = answer["token"].to_s
          host = answer["host"].to_s
          raise Error, "the GitHub broker returned no token for #{spec.name}" if token.empty? || host.empty?

          Rendered.new(name: spec.name, env: env(token, host), value: token,
                       ttl_ms: Integer(answer["ttl_seconds"] || 0) * 1000)
        end

        private

        sig { params(token: String, host: String).returns(T::Hash[String, String]) }
        def env(token, host)
          key = "credential.https://#{host}.helper"
          env = { "GH_TOKEN" => token, "GITHUB_TOKEN" => token, "GIT_TERMINAL_PROMPT" => "0",
                  "GIT_CONFIG_COUNT" => "2", "GIT_CONFIG_KEY_0" => key, "GIT_CONFIG_VALUE_0" => "",
                  "GIT_CONFIG_KEY_1" => key, "GIT_CONFIG_VALUE_1" => HELPER }
          env.merge!("GH_HOST" => host, "GH_ENTERPRISE_TOKEN" => token) unless host == PUBLIC_HOST
          env
        end

        sig { params(spec: Contracts::CredentialSpec).returns(T::Hash[String, T.untyped]) }
        def issue(spec)
          base = @broker_url
          raise Error, "github credential #{spec.name} needs FLEET_CREDENTIAL_BROKER_URL" if base.nil?

          uri = URI.parse("#{base.chomp('/')}/credentials/github")
          response = post(uri, spec)
          unless response.code.to_i == 200
            raise Error, "the GitHub broker refused #{spec.name} with HTTP #{response.code}"
          end

          parsed = JSON.parse(response.body.to_s)
          raise Error, "the GitHub broker answered #{spec.name} with no object" unless parsed.is_a?(Hash)

          parsed
        rescue JSON::ParserError
          raise Error, "the GitHub broker answered #{spec.name} with a body that is not JSON"
        end

        sig { params(uri: URI::Generic, spec: Contracts::CredentialSpec).returns(Net::HTTPResponse) }
        def post(uri, spec)
          request = Net::HTTP::Post.new(uri)
          request["X-Vault-Token"] = @run_token
          request["Content-Type"] = "application/json"
          request.body = JSON.generate("credential" => spec.name)
          Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: TIMEOUT_SECONDS,
                                              read_timeout: TIMEOUT_SECONDS) { |http| http.request(request) }
        rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError => e
          raise Error, "the GitHub broker could not be reached for #{spec.name}: #{e.class}"
        end
      end
    end
  end
end

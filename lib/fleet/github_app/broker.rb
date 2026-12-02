# typed: strict
# frozen_string_literal: true

require "openssl"
require "time"
require "vault"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/vault_kv"
require "fleet/vault_policy"
require "fleet/github_app/api"
require "fleet/github_app/config"
require "fleet/github_app/jwt"
require "fleet/github_app/token_records"

module Fleet
  module GithubApp
    # Mints GitHub App installation tokens for runs (design §10, GitHub engine: "a small
    # Fleet broker"). A sandbox asks for one of its run's github credentials by name and
    # proves which run it is with its Vault run token: the broker looks the token up with
    # that token itself (`auth/token/lookup-self`, in every run policy), so a revoked or
    # expired token, or one control did not issue for a run, gets nothing. Everything else
    # comes from the run's deployed plan, never from the request: the credential must be a
    # github credential a server or script the sandbox opens is bound to, and the token is narrowed to
    # its `repos` and `permissions`. GitHub's answer is checked against both before the token
    # is handed out.
    #
    # The token is recorded (TokenRecords) so the run's teardown revokes it, and a second
    # request for it within its life gets the same token back.
    #
    # The platform `github` tool service (Fleet::MCP::Github) mints through
    # `issue_for_service` instead: it runs in the control plane, which resolved the run from
    # its mount bearer, so there is no run token to look up. The credential must then be bound
    # to a platform tool service of the run's plan (`VaultPolicy.service_credentials`). A read
    # call gets a read-only token (every permission narrowed to `read`, recorded as
    # `<credential>.read`), a write call the credential's declared permissions. Both are
    # recorded, so `revoke_run` revokes them with the run's other GitHub tokens.
    class Broker
      extend T::Sig

      class Error < StandardError; end
      class Unauthenticated < Error; end
      class Denied < Error; end

      class Issued < T::Struct
        const :token, String
        const :expires_at, String
        const :ttl_seconds, Integer
        const :host, String

        extend T::Sig

        sig { returns(String) }
        def inspect
          "#<Fleet::GithubApp::Broker::Issued host=#{host} expires_at=#{expires_at} token=[REDACTED]>"
        end
        alias to_s inspect
      end

      OPEN = T.let([Contracts::RunStatus::PENDING, Contracts::RunStatus::RUNNING, Contracts::RunStatus::WAITING_HUMAN,
                    Contracts::RunStatus::WAITING_APPROVAL].freeze, T::Array[String])
      # A recorded token with less than this left is replaced rather than handed out again.
      REUSE_MARGIN_MS = 600_000
      # The repository permission GitHub offers only at write; a read-only token leaves it out.
      WRITE_ONLY = "workflows"
      # The record suffix of a tool service's read-only token (`<credential>.read`).
      READ_SUFFIX = ".read"

      sig do
        params(config: Config, vault_address: String, vault: ::Vault::Client, store: Registry::Store, api: Api,
               records: TokenRecords, clock_ms: T.proc.returns(Integer)).void
      end
      def initialize(config:, vault_address:, vault:, store:, api:, records:, # rubocop:disable Metrics/ParameterLists
                     clock_ms: -> { Integer(Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)) })
        @config = config
        @vault_address = vault_address
        @vault = vault
        @store = store
        @api = api
        @records = records
        @clock_ms = clock_ms
      end

      sig { params(run_token: String, credential: String).returns(Issued) }
      def issue(run_token:, credential:)
        run_id = run_of(run_token)
        plan = plan_of(run_id)
        spec = credential_for(run_id, plan, credential, VaultPolicy.sandbox_credentials(plan),
                              "a server or script the sandbox opens")
        scoped(run_id, credential, spec, spec.permissions)
      end

      # A token for the run's github credential bound to a platform tool service, for the
      # `github` tool service in the control plane: read-only for a read call.
      sig { params(run_id: String, credential: String, read_only: T::Boolean).returns(Issued) }
      def issue_for_service(run_id:, credential:, read_only:)
        plan = plan_of(run_id)
        spec = credential_for(run_id, plan, credential, VaultPolicy.service_credentials(plan),
                              "a platform tool service")
        permissions = read_only ? Broker.read_only(spec.permissions) : spec.permissions
        record = permissions == spec.permissions ? credential : "#{credential}#{READ_SUFFIX}"
        scoped(run_id, record, spec, permissions)
      end

      # `permissions` narrowed to reading: every access becomes `read`, and a permission GitHub
      # offers only at write is left out (metadata:read stands in when nothing is left, since a
      # token request without permissions would get every permission of the installation).
      sig { params(permissions: T::Hash[String, String]).returns(T::Hash[String, String]) }
      def self.read_only(permissions)
        narrowed = permissions.except(WRITE_ONLY).transform_values { "read" }
        narrowed.empty? ? { "metadata" => "read" } : narrowed
      end

      private

      # The recorded token `record` while it has time left, else a fresh one with exactly
      # `permissions` on the credential's repos, recorded under `record`.
      sig do
        params(run_id: String, record: String, spec: Contracts::CredentialSpec,
               permissions: T::Hash[String, String]).returns(Issued)
      end
      def scoped(run_id, record, spec, permissions)
        ending!(run_id)
        now = @clock_ms.call
        recorded = @records.get(run_id, record)
        unless recorded.nil?
          return issued(recorded.token, recorded.expires_at, now) if fresh?(recorded, now)

          @api.revoke(recorded.token)
        end
        token = mint(spec, permissions, now)
        unless @records.put(run_id, record, token, version: recorded&.version || 0)
          # Another call minted for this credential meanwhile and recorded first: use its token.
          @api.revoke(token.token)
          return winner(run_id, record, now)
        end
        settle!(run_id, record, token)
        issued(token.token, token.expires_at, now)
      end

      # The token a concurrent call recorded for `record`.
      sig { params(run_id: String, record: String, now: Integer).returns(Issued) }
      def winner(run_id, record, now)
        recorded = @records.get(run_id, record)
        raise Error, "another call replaced the GitHub token for #{record}; try again" if recorded.nil?

        issued(recorded.token, recorded.expires_at, now)
      end

      # Refuses a run whose teardown has begun revoking its GitHub tokens.
      sig { params(run_id: String).void }
      def ending!(run_id)
        raise Denied, "run #{run_id} is ending; its GitHub tokens are being revoked" if @records.revoking?(run_id)
      end

      # After a fresh token is recorded: when the run's teardown began meanwhile (its marker is
      # set, so its sweep may have missed this record) or the run closed, the token is revoked
      # here and the call refused (TokenRecords explains the ordering).
      sig { params(run_id: String, record: String, token: Api::Token).void }
      def settle!(run_id, record, token)
        return unless @records.revoking?(run_id) || !OPEN.include?(@store.get_run(run_id)&.status)

        @api.revoke(token.token)
        @records.delete(run_id, record)
        raise Denied, "run #{run_id} ended while its GitHub token was minted; the token was revoked"
      end

      # The run the token was issued for, from its own lookup.
      sig { params(run_token: String).returns(String) }
      def run_of(run_token)
        raise Unauthenticated, "no run token" if run_token.empty?

        data = ::Vault::Client.new(address: @vault_address, token: run_token).auth_token.lookup_self.data
        run_id = data.dig(:meta, :run_id).to_s
        raise Unauthenticated, "the token was not issued for a run" if run_id.empty?

        run_id
      rescue ::Vault::HTTPClientError
        raise Unauthenticated, "the run token is not valid"
      end

      # The deployed plan of an open run.
      sig { params(run_id: String).returns(Contracts::RunPlan) }
      def plan_of(run_id)
        run = @store.get_run(run_id)
        raise Denied, "run #{run_id} is not open" if run.nil? || !OPEN.include?(run.status)

        plan = @store.find_agent_version(run.agent, bundle_hash: run.bundle_hash)&.plan
        raise Denied, "run #{run_id} has no deployed plan" if plan.nil?

        plan
      end

      # The plan's github credential `name`, when it is among `bound` (the names bound to `what`).
      sig do
        params(run_id: String, plan: Contracts::RunPlan, name: String, bound: T::Array[String], what: String)
          .returns(Contracts::CredentialSpec)
      end
      def credential_for(run_id, plan, name, bound, what)
        spec = plan.credentials.find { |c| c.name == name && c.engine == "github" }
        raise Denied, "run #{run_id} has no github credential #{name} bound to #{what}" unless
          spec && bound.include?(name)

        spec
      end

      sig { params(record: TokenRecords::Record, now: Integer).returns(T::Boolean) }
      def fresh?(record, now)
        expires_ms(record.expires_at) - now > REUSE_MARGIN_MS
      end

      sig do
        params(spec: Contracts::CredentialSpec, permissions: T::Hash[String, String], now: Integer).returns(Api::Token)
      end
      def mint(spec, permissions, now)
        owner, repo = spec.repos.first.to_s.split("/", 2)
        jwt = Jwt.encode(app_id: T.must(@config.app_id), key: private_key, now_ms: now)
        installation = @api.installation_id(jwt, owner.to_s, repo.to_s)
        names = spec.repos.map { |r| r.split("/", 2).last.to_s }
        token = @api.create_token(jwt, installation, repositories: names, permissions: permissions)
        return token if granted(token.permissions, permissions) == permissions && token.repositories.sort == names.sort

        @api.revoke(token.token)
        raise Denied, "GitHub scoped the token for #{spec.name} differently than requested; it was revoked"
      end

      # What GitHub granted, less the metadata:read it adds to every installation token.
      sig do
        params(granted: T::Hash[String, String], requested: T::Hash[String, String]).returns(T::Hash[String, String])
      end
      def granted(granted, requested)
        return granted if requested.key?("metadata") || granted["metadata"] != "read"

        granted.except("metadata")
      end

      sig { returns(OpenSSL::PKey::RSA) }
      def private_key
        path = T.must(@config.key_path)
        pem = @vault.logical.read(VaultKv.data_path(path))&.data&.dig(:data, :private_key)
        raise Error, "no GitHub App private key at #{path}" if pem.nil?

        OpenSSL::PKey::RSA.new(pem.to_s)
      end

      sig { params(token: String, expires_at: String, now: Integer).returns(Issued) }
      def issued(token, expires_at, now)
        Issued.new(token: token, expires_at: expires_at, ttl_seconds: [(expires_ms(expires_at) - now) / 1000, 0].max,
                   host: @config.host)
      end

      sig { params(iso: String).returns(Integer) }
      def expires_ms(iso)
        Time.iso8601(iso).to_i * 1000
      rescue ArgumentError
        0
      end
    end
  end
end

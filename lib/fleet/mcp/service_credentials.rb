# typed: strict
# frozen_string_literal: true

require "uri"
require "vault"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/credential_rules"
require "fleet/tool_tokens"
require "fleet/vault_kv"
require "fleet/sandbox/credential_engines"
require "fleet/github_app/broker"

module Fleet
  module MCP
    # A credential a platform tool service leased for one run (ADR-0011). `fields` holds what
    # the engine issued, by name; `value` is the one string most services need. Never
    # printed: inspect names the credential and lease only.
    #
    #   kubernetes  token, namespace, cluster                 value: token
    #   aws         access_key_id, secret_access_key,         value: none (several values)
    #               session_token, region (when set)
    #   database    username, password, url                   value: url
    #   kv          the secret's keys                         value: the key the credential's
    #                                                         inject maps `var` to, else its only key
    #   github      token, expires_at, host                   value: token
    class Lease < T::Struct
      const :name, String
      const :engine, String
      const :fields, T::Hash[String, String]
      const :lease_id, T.nilable(String), default: nil
      const :ttl_ms, T.nilable(Integer), default: nil
      const :inject, T::Hash[String, String], default: {}

      extend T::Sig

      class Error < StandardError; end

      sig { params(var: T.nilable(String)).returns(String) }
      def value(var = nil)
        case engine
        when "kubernetes", "github" then fields.fetch("token")
        when "database" then fields.fetch("url")
        when "kv" then kv_value(var)
        else raise Error, "#{engine} credential #{name} leases several values; read them from fields"
        end
      end

      sig { returns(String) }
      def inspect
        "#<Fleet::MCP::Lease name=#{name} engine=#{engine} lease_id=#{lease_id} [REDACTED]>"
      end
      alias to_s inspect

      private

      sig { params(var: T.nilable(String)).returns(String) }
      def kv_value(var)
        key = (var && inject[var]) || (fields.keys.first if fields.size == 1)
        if key.nil?
          raise Error, "kv credential #{name} has #{fields.size} keys; map #{var || 'the value'} to one with the " \
                       "credential's inject"
        end
        raise Error, "kv credential #{name} has no key #{key.inspect}" unless fields.key?(key)

        fields.fetch(key)
      end
    end

    # Leases a run's credentials for the platform tool services, with the run's tool token
    # (Fleet::ToolTokens), at first use (design §10 principle 2), and keeps each lease for the
    # process until shortly before it ends. Every lease is a child of the tool token, so
    # revoking the run token ends them all. Errors name the credential, the path and the
    # HTTP status, never a value.
    #
    # A github credential is the exception: a GitHub token cannot be a Vault lease, so the
    # control plane's GitHub App broker mints it (Fleet::GithubApp::Broker#issue_for_service),
    # read-only for a read call, and the run's teardown revokes every token the broker recorded
    # for the run (Control::Vault#revoke_run). No tool token is involved.
    class ServiceCredentials
      extend T::Sig

      Error = Lease::Error
      # A lease is used until this long before it ends, or half its life when that is sooner.
      REFRESH_MARGIN_MS = 60_000

      sig do
        params(tool_tokens: ToolTokens, vault_address: String, github: T.nilable(GithubApp::Broker),
               clock_ms: T.proc.returns(Integer)).void
      end
      def initialize(tool_tokens:, vault_address:, github: nil,
                     clock_ms: -> { Integer(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)) })
        @tool_tokens = tool_tokens
        @github = github
        @vault_address = vault_address
        @clock_ms = clock_ms
        @mutex = T.let(Mutex.new, Mutex)
        @cache = T.let({}, T::Hash[[String, String, T::Boolean], [Lease, T.nilable(Integer)]])
      end

      # The run's lease of `spec`, leasing it on first use or when the cached one is due.
      # `read_only` (a read call) matters only to a github credential, whose read calls get a
      # read-only token.
      sig { params(run_id: String, spec: Contracts::CredentialSpec, read_only: T::Boolean).returns(Lease) }
      def lease(run_id, spec, read_only: false)
        now = @clock_ms.call
        github = spec.engine == "github"
        key = [run_id, spec.name, github && read_only]
        cached, refresh_at = @mutex.synchronize do
          prune(now)
          @cache[key]
        end
        return cached if cached && (refresh_at.nil? || now < refresh_at)

        fresh = github ? github_token(run_id, spec, read_only) : issue(run_id, spec)
        ttl = fresh.ttl_ms
        @mutex.synchronize { @cache[key] = [fresh, ttl.nil? ? nil : now + ttl - [REFRESH_MARGIN_MS, ttl / 2].min] }
        fresh
      end

      private

      # Drops leases that are due, so a finished run's leases do not stay in memory.
      sig { params(now: Integer).void }
      def prune(now)
        @cache.delete_if { |_, (_, refresh_at)| !refresh_at.nil? && now >= refresh_at }
      end

      # An installation token from the broker, as a lease that lasts as long as the token.
      sig { params(run_id: String, spec: Contracts::CredentialSpec, read_only: T::Boolean).returns(Lease) }
      def github_token(run_id, spec, read_only)
        broker = @github
        raise Error, "github credential #{spec.name} needs the GitHub App broker (FLEET_GITHUB_APP_ID)" if broker.nil?

        issued = broker.issue_for_service(run_id: run_id, credential: spec.name, read_only: read_only)
        Lease.new(name: spec.name, engine: "github", ttl_ms: issued.ttl_seconds * 1000,
                  fields: { "token" => issued.token, "expires_at" => issued.expires_at, "host" => issued.host })
      rescue GithubApp::Broker::Error, GithubApp::Api::Error => e
        raise Error, "github credential #{spec.name}: #{e.message}"
      end

      sig { params(run_id: String, spec: Contracts::CredentialSpec).returns(Lease) }
      def issue(run_id, spec)
        token = @tool_tokens.get(run_id)
        raise Error, "run #{run_id} has no tool token; its credentials have ended" if token.nil?

        leases = Sandbox::CredentialEngines::Leases.new(::Vault::Client.new(address: @vault_address,
                                                                            token: token.token))
        fields, secret = engine_fields(leases, spec)
        Lease.new(name: spec.name, engine: spec.engine, fields: fields, lease_id: secret.lease_id,
                  ttl_ms: Sandbox::CredentialEngines::Leases.ttl_ms(secret), inject: spec.inject)
      rescue Sandbox::CredentialEngines::Error => e
        raise Error, e.message
      end

      sig do
        params(leases: Sandbox::CredentialEngines::Leases, spec: Contracts::CredentialSpec)
          .returns([T::Hash[String, String], ::Vault::Secret])
      end
      def engine_fields(leases, spec)
        case spec.engine
        when "kubernetes" then kubernetes(leases, spec)
        when "aws" then aws(leases, spec)
        when "database" then database(leases, spec)
        when "kv" then kv(leases, spec)
        else raise Error, "#{spec.engine} credential #{spec.name} cannot be leased by a platform tool service yet"
        end
      end

      sig do
        params(leases: Sandbox::CredentialEngines::Leases, spec: Contracts::CredentialSpec)
          .returns([T::Hash[String, String], ::Vault::Secret])
      end
      def kubernetes(leases, spec)
        secret = leases.write("#{CredentialRules.kubernetes_mount(spec)}/creds/#{leases.role(spec)}", spec,
                              leases.kubernetes_params(spec))
        token = secret.data[:service_account_token].to_s
        raise Error, "kubernetes lease for #{spec.name} has no service_account_token" if token.empty?

        [{ "token" => token, "namespace" => (secret.data[:service_account_namespace] || spec.namespace).to_s,
           "cluster" => CredentialRules.kubernetes_cluster(spec) }, secret]
      end

      sig do
        params(leases: Sandbox::CredentialEngines::Leases, spec: Contracts::CredentialSpec)
          .returns([T::Hash[String, String], ::Vault::Secret])
      end
      def aws(leases, spec)
        secret = leases.write("aws/creds/#{leases.role(spec)}", spec, ttl: "#{CredentialRules.aws_ttl_seconds(spec)}s")
        key = secret.data[:access_key].to_s
        session = (secret.data[:security_token] || secret.data[:session_token]).to_s
        raise Error, "aws lease for #{spec.name} is not STS (no access key or session token)" if
          key.empty? || session.empty?

        fields = { "access_key_id" => key, "secret_access_key" => secret.data[:secret_key].to_s,
                   "session_token" => session }
        region = spec.region
        fields["region"] = region unless region.nil?
        [fields, secret]
      end

      sig do
        params(leases: Sandbox::CredentialEngines::Leases, spec: Contracts::CredentialSpec)
          .returns([T::Hash[String, String], ::Vault::Secret])
      end
      def database(leases, spec)
        target = spec.target
        raise Error, "database credential #{spec.name} needs a target" if target.nil?

        secret = leases.read("database/creds/#{leases.role(spec)}", spec)
        user = secret.data[:username].to_s
        password = secret.data[:password].to_s
        raise Error, "database lease for #{spec.name} has no username" if user.empty?

        uri = URI.parse(target)
        userinfo = "#{URI.encode_www_form_component(user)}:#{URI.encode_www_form_component(password)}"
        query = uri.query.nil? ? "" : "?#{uri.query}"
        url = "postgresql://#{userinfo}@#{uri.host}:#{uri.port || 5432}#{uri.path}#{query}"
        [{ "username" => user, "password" => password, "url" => url }, secret]
      end

      sig do
        params(leases: Sandbox::CredentialEngines::Leases, spec: Contracts::CredentialSpec)
          .returns([T::Hash[String, String], ::Vault::Secret])
      end
      def kv(leases, spec)
        path = spec.path
        raise Error, "kv credential #{spec.name} needs a path" if path.nil?

        problem = VaultKv.error(path)
        raise Error, "kv credential #{spec.name}: #{problem}" unless problem.nil?

        secret = leases.read(VaultKv.data_path(path), spec)
        data = T.cast(secret.data.to_h[:data] || {}, T::Hash[T.untyped, T.untyped])
        [data.to_h { |k, v| [k.to_s, v.to_s] }, secret]
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "vault"
require "fleet/contracts"
require "fleet/vault_kv"
require "fleet/sandbox/credential_engines"
require "fleet/sandbox/github_credential"

module Fleet
  module Sandbox
    # Issues credentials at use (design §10): the first tool that needs a credential leases
    # it with the run token and renders it as environment variables and files. Leases are
    # cached per run and leased again shortly before they end, so a run longer than an STS
    # session or a GitHub token keeps working; every lease dies with the run token (and
    # GitHub tokens with the run's teardown). Values are never logged; callers only see the
    # rendered env/file names in audit output.
    #
    # Engine mapping (CredentialEngines, GithubCredential):
    #   kubernetes  <mount>/creds/<role>     => kubeconfig file, KUBECONFIG (mount per cluster)
    #   kv          <mount>/data/<rest> (v2, `path` is <mount>/<rest>, see Fleet::VaultKv)
    #                                        => env from data keys (upcased) or the inject map
    #   aws         aws/creds/<role> (STS)   => AWS_ACCESS_KEY_ID / _SECRET_ACCESS_KEY / _SESSION_TOKEN, AWS_REGION
    #   database    database/creds/<role>    => PGHOST / PGPORT / PGDATABASE / PGUSER / PGPASSWORD
    #   github      the control plane broker => GH_TOKEN, GITHUB_TOKEN, a git credential helper
    #
    # A credential with `require_approval` is only leased for an approved invocation
    # (design §10 principle 4): `render`/`env_for` refuse it unless the caller says the
    # invocation was approved, and `value_for` (catalog servers, connected once per run)
    # always refuses it.
    class Credentials
      extend T::Sig

      Error = CredentialEngines::Error
      Rendered = CredentialEngines::Rendered

      DEFAULT_DIR = "/tmp/fleet/creds"
      K8S_SERVER_ENV = KubernetesClusters::SERVER_ENV
      K8S_CA_ENV = KubernetesClusters::CA_ENV
      K8S_CLUSTERS_ENV = KubernetesClusters::ENV_VAR
      BROKER_ENV = "FLEET_CREDENTIAL_BROKER_URL"
      # A lease is renewed this long before it ends, or at half its life when that is sooner.
      REFRESH_MARGIN_MS = 60_000
      Engine = T.type_alias do
        T.any(CredentialEngines::Kubernetes, CredentialEngines::Aws, CredentialEngines::Database,
              CredentialEngines::Github)
      end

      sig do
        params(vault: ::Vault::Client, dir: String, env: T::Hash[String, String],
               clock_ms: T.proc.returns(Integer)).void
      end
      def initialize(vault:, dir: DEFAULT_DIR, env: ENV.to_h,
                     clock_ms: -> { Integer(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)) })
        @vault = vault
        @clock_ms = clock_ms
        @cache = T.let({}, T::Hash[String, [Rendered, T.nilable(Integer)]]) # name => [rendered, refresh at]
        @kv = T.let({}, T::Hash[String, ::Vault::Secret])
        leases = CredentialEngines::Leases.new(vault)
        @engines = T.let({
                           "kubernetes" => CredentialEngines::Kubernetes.new(leases, dir, env),
                           "aws" => CredentialEngines::Aws.new(leases), "database" => CredentialEngines::Database.new(leases),
                           "github" => CredentialEngines::Github.new(env[BROKER_ENV], vault.token.to_s)
                         }, T::Hash[String, Engine])
      end

      # Builds a client from VAULT_ADDR / VAULT_TOKEN (the run token issued at sandbox start).
      sig { params(env: T::Hash[String, String], dir: String).returns(Credentials) }
      def self.from_env(env: ENV.to_h, dir: DEFAULT_DIR)
        address = env["VAULT_ADDR"]
        token = env["VAULT_TOKEN"]
        raise Error, "VAULT_ADDR and VAULT_TOKEN are required to render credentials" if address.nil? || token.nil?

        new(vault: ::Vault::Client.new(address: address, token: token), dir: dir, env: env)
      end

      sig { params(spec: Fleet::Contracts::CredentialSpec, approved: T::Boolean).returns(Rendered) }
      def render(spec, approved: false)
        gate!(spec, approved)
        now = @clock_ms.call
        cached, refresh_at = @cache[spec.name]
        return cached if cached && (refresh_at.nil? || now < refresh_at)

        rendered = spec.engine == "kv" ? render_kv(spec) : engine(spec).render(spec)
        @cache[spec.name] = [rendered, refresh_at(rendered, now)]
        rendered
      end

      sig do
        params(specs: T::Array[Fleet::Contracts::CredentialSpec], approved: T::Boolean).returns(T::Hash[String, String])
      end
      def env_for(specs, approved: false)
        specs.map { |spec| render(spec, approved: approved).env }.reduce({}, :merge)
      end

      # The one value a catalog server's `inject` variable `var` carries (design §9.2): a
      # kubernetes credential's kubeconfig path; a database credential's URL; a github
      # credential's token; a kv secret's value under the key the credential's own `inject`
      # maps `var` to, else its only key. aws leases several values and cannot fill one.
      sig { params(spec: Fleet::Contracts::CredentialSpec, var: String).returns(String) }
      def value_for(spec, var)
        gate!(spec, false)
        return kv_value(spec, var) if spec.engine == "kv"

        value = render(spec).value
        raise Error, "#{spec.engine} credential #{spec.name} cannot be injected as the single value #{var}" if
          value.nil?

        value
      end

      private

      sig { params(spec: Fleet::Contracts::CredentialSpec).returns(Engine) }
      def engine(spec)
        @engines.fetch(spec.engine) do
          raise Error, "unsupported credential engine #{spec.engine.inspect} (#{spec.name})"
        end
      end

      sig { params(rendered: Rendered, now: Integer).returns(T.nilable(Integer)) }
      def refresh_at(rendered, now)
        ttl = rendered.ttl_ms
        ttl.nil? ? nil : now + ttl - [REFRESH_MARGIN_MS, ttl / 2].min
      end

      sig { params(spec: Fleet::Contracts::CredentialSpec, approved: T::Boolean).void }
      def gate!(spec, approved)
        return unless spec.require_approval && !approved

        raise Error, "credential #{spec.name} requires approval; it is only issued to an approved invocation"
      end

      # The KV v2 secret, read once per run.
      sig { params(spec: Fleet::Contracts::CredentialSpec).returns(::Vault::Secret) }
      def kv_secret(spec)
        @kv[spec.name] ||= begin
          path = spec.path
          raise Error, "kv credential #{spec.name} needs a path" if path.nil?

          problem = VaultKv.error(path)
          raise Error, "kv credential #{spec.name}: #{problem}" unless problem.nil?

          CredentialEngines::Leases.new(@vault).read(VaultKv.data_path(path), spec)
        end
      end

      sig { params(spec: Fleet::Contracts::CredentialSpec).returns(T::Hash[String, T.untyped]) }
      def kv_data(spec)
        (kv_secret(spec).data[:data] || {}).transform_keys(&:to_s)
      end

      sig { params(spec: Fleet::Contracts::CredentialSpec, var: String).returns(String) }
      def kv_value(spec, var)
        data = kv_data(spec)
        key = spec.inject[var] || (data.keys.first if data.size == 1)
        if key.nil?
          raise Error, "kv credential #{spec.name} has #{data.size} keys; map #{var} to one with the " \
                       "credential's inject"
        end
        raise Error, "kv credential #{spec.name} has no key #{key.inspect}" unless data.key?(key)

        data[key].to_s
      end

      sig { params(spec: Fleet::Contracts::CredentialSpec).returns(Rendered) }
      def render_kv(spec)
        secret = kv_secret(spec)
        data = kv_data(spec)
        env = if spec.inject.empty?
                data.to_h { |k, v| [k.upcase, v.to_s] }
              else
                spec.inject.to_h do |var, key|
                  raise Error, "kv credential #{spec.name} has no key #{key.inspect}" unless data.key?(key)

                  [var, data[key].to_s]
                end
              end
        Rendered.new(name: spec.name, env: env, lease_id: secret.lease_id)
      end
    end
  end
end

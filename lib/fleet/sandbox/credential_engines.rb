# typed: strict
# frozen_string_literal: true

require "fileutils"
require "uri"
require "yaml"
require "vault"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/credential_rules"
require "fleet/kubernetes_clusters"

module Fleet
  module Sandbox
    # One renderer per Vault-leased engine (design §10). Each leases with the run token and
    # turns the lease into what a CLI reads (environment variables and files) and the one
    # value a catalog server's `inject` variable can carry. Fleet::Sandbox::Credentials
    # caches, gates and refreshes; this module only talks to Vault.
    module CredentialEngines
      class Error < StandardError; end

      class Rendered < T::Struct
        const :name, String
        const :env, T::Hash[String, String], default: {}
        const :files, T::Hash[String, String], default: {} # logical name => path on disk
        const :lease_id, T.nilable(String), default: nil
        # What a catalog server's inject variable gets; nil for an engine that leases several
        # values (aws).
        const :value, T.nilable(String), default: nil
        # The lease's lifetime, when it has one; Credentials leases again before it ends.
        const :ttl_ms, T.nilable(Integer), default: nil

        extend T::Sig

        sig { returns(String) }
        def inspect
          "#<Fleet::Sandbox::Credentials::Rendered name=#{name} env=#{env.keys} lease_id=#{lease_id} [REDACTED]>"
        end
        alias to_s inspect
      end

      # Reads and writes under the run token. Errors name the path and status, never the body.
      class Leases
        extend T::Sig

        sig { params(vault: ::Vault::Client).void }
        def initialize(vault)
          @vault = vault
        end

        sig { params(path: String, spec: Contracts::CredentialSpec).returns(::Vault::Secret) }
        def read(path, spec)
          answer(@vault.logical.read(path), path, spec)
        rescue ::Vault::HTTPError => e
          raise Error, "vault read of #{path} for credential #{spec.name} failed with HTTP #{e.code}"
        end

        sig do
          params(path: String, spec: Contracts::CredentialSpec, params: T::Hash[Symbol, String]).returns(::Vault::Secret)
        end
        def write(path, spec, params)
          written = @vault.logical.write(path, params) # true for an empty (204) answer
          answer(written.is_a?(::Vault::Secret) ? written : nil, path, spec)
        rescue ::Vault::HTTPError => e
          raise Error, "vault write of #{path} for credential #{spec.name} failed with HTTP #{e.code}"
        end

        sig { params(spec: Contracts::CredentialSpec).returns(String) }
        def role(spec)
          CredentialRules.role!(spec)
        rescue ArgumentError => e
          raise Error, e.message
        end

        sig { params(spec: Contracts::CredentialSpec).returns(T::Hash[Symbol, String]) }
        def kubernetes_params(spec)
          CredentialRules.kubernetes_lease_params(spec)
        rescue ArgumentError => e
          raise Error, e.message
        end

        sig { params(secret: ::Vault::Secret).returns(T.nilable(Integer)) }
        def self.ttl_ms(secret)
          seconds = secret.lease_duration.to_i
          seconds.positive? ? seconds * 1000 : nil
        end

        private

        sig do
          params(secret: T.nilable(::Vault::Secret), path: String, spec: Contracts::CredentialSpec)
            .returns(::Vault::Secret)
        end
        def answer(secret, path, spec)
          raise Error, "vault returned nothing at #{path} for credential #{spec.name}" if secret.nil?

          secret
        end
      end

      # <mount>/creds/<role> (a write with the credential's kubernetes_namespace: the
      # engine issues a service account token in that namespace; the mount is the
      # credential's cluster's, CredentialRules.kubernetes_mount) =>
      # a kubeconfig file, KUBECONFIG (or the credential's inject name for it), for that
      # cluster's API server and CA (Fleet::KubernetesClusters).
      class Kubernetes
        extend T::Sig

        IN_CLUSTER = "https://kubernetes.default.svc"

        sig { params(leases: Leases, dir: String, env: T::Hash[String, String]).void }
        def initialize(leases, dir, env)
          @leases = leases
          @dir = dir
          @env = env
        end

        sig { params(spec: Contracts::CredentialSpec).returns(Rendered) }
        def render(spec)
          cluster = cluster_entry(spec)
          secret = @leases.write("#{CredentialRules.kubernetes_mount(spec)}/creds/#{@leases.role(spec)}", spec,
                                 @leases.kubernetes_params(spec))
          token = secret.data[:service_account_token].to_s
          raise Error, "kubernetes lease for #{spec.name} has no service_account_token" if token.empty?

          FileUtils.mkdir_p(@dir, mode: 0o700)
          path = File.join(@dir, "#{spec.name}.kubeconfig")
          File.write(path, kubeconfig(token, secret.data[:service_account_namespace].to_s, cluster), perm: 0o600)
          Rendered.new(name: spec.name, env: { spec.inject.fetch("KUBECONFIG", "KUBECONFIG") => path },
                       files: { "kubeconfig" => path }, lease_id: secret.lease_id, value: path,
                       ttl_ms: Leases.ttl_ms(secret))
        end

        private

        # The kubeconfig cluster entry for the credential's cluster: the configured one, or the
        # in-cluster API server for the default cluster when no cluster is configured.
        sig { params(spec: Contracts::CredentialSpec).returns(T::Hash[String, String]) }
        def cluster_entry(spec)
          name = CredentialRules.kubernetes_cluster(spec)
          clusters = KubernetesClusters.from_env(@env)
          return { "server" => IN_CLUSTER } if clusters.empty? && name == KubernetesClusters::DEFAULT

          cluster = clusters.fetch(name)
          entry = { "server" => cluster.server }
          ca_file = cluster.ca_file
          ca_data = cluster.ca_data
          entry["certificate-authority"] = ca_file unless ca_file.nil?
          entry["certificate-authority-data"] = ca_data unless ca_data.nil?
          entry
        rescue KubernetesClusters::Error => e
          raise Error, "kubernetes credential #{spec.name}: #{e.message}"
        end

        sig { params(token: String, namespace: String, cluster: T::Hash[String, String]).returns(String) }
        def kubeconfig(token, namespace, cluster)
          context = { "cluster" => "fleet", "user" => "fleet" }
          context["namespace"] = namespace unless namespace.empty?
          {
            "apiVersion" => "v1", "kind" => "Config", "current-context" => "fleet",
            "clusters" => [{ "name" => "fleet", "cluster" => cluster }],
            "contexts" => [{ "name" => "fleet", "context" => context }],
            "users" => [{ "name" => "fleet", "user" => { "token" => token } }]
          }.to_yaml
        end
      end

      # aws/creds/<role>, written with the STS session length (CredentialRules.aws_ttl_seconds)
      # => AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN, AWS_REGION and
      # AWS_DEFAULT_REGION (when the credential names a region). Only STS credentials are
      # accepted: a lease without a session token is an IAM user's long-lived key, which the
      # design does not hand to agents. The CLI is also told not to consult the instance
      # metadata service, so it can never fall back to the node's role.
      class Aws
        extend T::Sig

        sig { params(leases: Leases).void }
        def initialize(leases)
          @leases = leases
        end

        sig { params(spec: Contracts::CredentialSpec).returns(Rendered) }
        def render(spec)
          secret = @leases.write("aws/creds/#{@leases.role(spec)}", spec,
                                 ttl: "#{CredentialRules.aws_ttl_seconds(spec)}s")
          key = secret.data[:access_key].to_s
          session = (secret.data[:security_token] || secret.data[:session_token]).to_s
          raise Error, "aws lease for #{spec.name} has no access key" if key.empty?
          raise Error, "aws lease for #{spec.name} is not STS (no session token); use an assumed_role role" if
            session.empty?

          env = { "AWS_ACCESS_KEY_ID" => key, "AWS_SECRET_ACCESS_KEY" => secret.data[:secret_key].to_s,
                  "AWS_SESSION_TOKEN" => session, "AWS_EC2_METADATA_DISABLED" => "true" }
          region = spec.region
          env.merge!("AWS_REGION" => region, "AWS_DEFAULT_REGION" => region) unless region.nil?
          Rendered.new(name: spec.name, env: env, lease_id: secret.lease_id, ttl_ms: Leases.ttl_ms(secret))
        end
      end

      # database/creds/<role> => libpq's PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD (and
      # PGSSLMODE from the target's sslmode), so `psql` connects as the leased user with no
      # arguments; a catalog server's inject variable gets the whole URL. The user is dropped
      # when its lease is revoked, with the run token.
      class Database
        extend T::Sig

        PORT = 5432

        sig { params(leases: Leases).void }
        def initialize(leases)
          @leases = leases
        end

        sig { params(spec: Contracts::CredentialSpec).returns(Rendered) }
        def render(spec)
          target = spec.target
          raise Error, "database credential #{spec.name} needs a target" if target.nil?

          secret = @leases.read("database/creds/#{@leases.role(spec)}", spec)
          user = secret.data[:username].to_s
          password = secret.data[:password].to_s
          raise Error, "database lease for #{spec.name} has no username" if user.empty?

          uri = URI.parse(target)
          Rendered.new(name: spec.name, env: env(uri, user, password), lease_id: secret.lease_id,
                       value: url(uri, user, password), ttl_ms: Leases.ttl_ms(secret))
        rescue URI::InvalidURIError
          raise Error, "database credential #{spec.name} has an invalid target"
        end

        private

        sig { params(uri: URI::Generic, user: String, password: String).returns(T::Hash[String, String]) }
        def env(uri, user, password)
          sslmode = URI.decode_www_form(uri.query.to_s).to_h["sslmode"]
          env = { "PGHOST" => uri.host.to_s, "PGPORT" => (uri.port || PORT).to_s,
                  "PGDATABASE" => uri.path.to_s.delete_prefix("/"), "PGUSER" => user, "PGPASSWORD" => password }
          env["PGSSLMODE"] = sslmode unless sslmode.nil?
          env
        end

        sig { params(uri: URI::Generic, user: String, password: String).returns(String) }
        def url(uri, user, password)
          userinfo = "#{URI.encode_www_form_component(user)}:#{URI.encode_www_form_component(password)}"
          query = uri.query.nil? ? "" : "?#{uri.query}"
          "postgresql://#{userinfo}@#{uri.host}:#{uri.port || PORT}#{uri.path}#{query}"
        end
      end
    end
  end
end

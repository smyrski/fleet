# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/schema/database_trigger"
require "fleet/vault_kv"

module Fleet
  # What each credential engine needs from its `spec.credentials` entry (design §10). Pure,
  # so the validator (errors at `fleet validate`), the Vault policy generator (which writes
  # roles and paths into HCL) and the sandbox agree:
  #
  #   kubernetes  role, namespace, cluster?     <mount>/creds/<role> with kubernetes_namespace, the
  #                                             mount `kubernetes` (default cluster) or
  #                                             `kubernetes-<cluster>` (kubernetes_mount)
  #   aws         role, region?, ttl 15m..1h    aws/creds/<role> (STS: assumed_role or federation_token)
  #   database    role, target                  database/creds/<role>, target postgres://host:port/db
  #   kv          path                          <mount>/data/<path> (Fleet::VaultKv)
  #   github      repos, permissions            minted by the control plane's GitHub App broker
  #
  # A field that belongs to another engine is an error rather than ignored: `repos` on an
  # aws credential would read as a scope that nothing enforces.
  module CredentialRules
    extend T::Sig

    SUPPORTED = %w[kubernetes kv aws database github].freeze
    ROLE_ENGINES = %w[kubernetes aws database].freeze
    # Vault role names go into a path and a policy: one segment, no globs or separators.
    SEGMENT = /\A[A-Za-z0-9_.-]+\z/
    # STS sessions last 15 minutes at least; the design keeps agent sessions under an hour.
    AWS_TTL_SECONDS = T.let(900..3600, T::Range[Integer])
    AWS_REGION = /\A[a-z]{2}(?:-[a-z]+)+-\d+\z/
    # A Kubernetes namespace is a DNS label (RFC 1123), at most 63 characters.
    K8S_NAMESPACE = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
    # The cluster a kubernetes credential without `cluster` is for.
    K8S_DEFAULT_CLUSTER = "default"
    GITHUB_REPO = %r{\A([A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)/([A-Za-z0-9_.-]+)\z}
    GITHUB_ACCESS = %w[read write].freeze
    # Repository permissions a GitHub App installation token can be narrowed to. Account
    # and organization permissions are not offered: a token scoped to repositories should
    # not also administer the organization.
    GITHUB_PERMISSIONS = %w[
      actions administration checks codespaces contents dependabot_secrets deployments environments issues
      metadata packages pages pull_requests repository_custom_properties repository_hooks repository_projects
      secret_scanning_alerts secrets security_events single_file statuses vulnerability_alerts workflows
    ].freeze
    # The engine each engine-specific field belongs to.
    FIELD_ENGINES = T.let({
      "role" => ROLE_ENGINES, "path" => %w[kv], "target" => %w[database], "region" => %w[aws],
      "namespace" => %w[kubernetes], "cluster" => %w[kubernetes], "repos" => %w[github], "permissions" => %w[github]
    }.freeze, T::Hash[String, T::Array[String]])

    class Problem < T::Struct
      const :field, String
      const :message, String
    end

    # Every problem with `spec`. `in_sandbox` is true when a catalog server or script is bound
    # to it, which is when a database credential needs a `target` (a credential that only
    # feeds a database trigger is leased by control against the trigger's own target).
    sig { params(spec: Contracts::CredentialSpec, in_sandbox: T::Boolean).returns(T::Array[Problem]) }
    def self.problems(spec, in_sandbox: true)
      unless SUPPORTED.include?(spec.engine)
        return [problem("engine", "#{spec.engine} credentials are not supported yet (#{SUPPORTED.join(', ')})")]
      end

      foreign_fields(spec) + role_problems(spec) + engine_problems(spec, in_sandbox)
    end

    # The role, checked: raises ArgumentError for a missing or unsafe one.
    sig { params(spec: Contracts::CredentialSpec).returns(String) }
    def self.role!(spec)
      role = spec.role
      raise ArgumentError, "#{spec.engine} credential #{spec.name} needs a role" if role.nil?
      raise ArgumentError, "#{spec.engine} credential #{spec.name} has an invalid role #{role.inspect}" unless
        SEGMENT.match?(role)

      role
    end

    # The body of a kubernetes credential's creds request. Vault's kubernetes secrets engine
    # issues on write and requires the namespace; the sandbox's renderer and a platform tool
    # service both lease with exactly this. Raises ArgumentError without a namespace.
    sig { params(spec: Contracts::CredentialSpec).returns(T::Hash[Symbol, String]) }
    def self.kubernetes_lease_params(spec)
      namespace = spec.namespace
      raise ArgumentError, "kubernetes credential #{spec.name} needs a namespace" if namespace.nil?

      { kubernetes_namespace: namespace, ttl: "#{spec.ttl_seconds}s" }
    end

    # The cluster a kubernetes credential is for: its `cluster`, or the platform's default.
    sig { params(spec: Contracts::CredentialSpec).returns(String) }
    def self.kubernetes_cluster(spec)
      spec.cluster || K8S_DEFAULT_CLUSTER
    end

    # The Vault mount of the kubernetes secrets engine for a credential's cluster. Vault's
    # engine is configured with one cluster's API server per mount, so each cluster has its
    # own: `kubernetes` for the default cluster, `kubernetes-<cluster>` for the others.
    sig { params(spec: Contracts::CredentialSpec).returns(String) }
    def self.kubernetes_mount(spec)
      cluster = kubernetes_cluster(spec)
      cluster == K8S_DEFAULT_CLUSTER ? "kubernetes" : "kubernetes-#{cluster}"
    end

    # The STS session length an aws credential asks Vault for: its ttl, within STS limits.
    sig { params(spec: Contracts::CredentialSpec).returns(Integer) }
    def self.aws_ttl_seconds(spec)
      spec.ttl_seconds.clamp(AWS_TTL_SECONDS.min, AWS_TTL_SECONDS.max)
    end

    sig { params(field: String, message: String).returns(Problem) }
    def self.problem(field, message)
      Problem.new(field: field, message: message)
    end

    sig { params(spec: Contracts::CredentialSpec).returns(T::Array[Problem]) }
    def self.foreign_fields(spec)
      FIELD_ENGINES.filter_map do |field, engines|
        value = spec.serialize[field]
        next if value.nil? || value == [] || value == {} || engines.include?(spec.engine)

        problem(field, "#{spec.engine} credential #{spec.name} does not take #{field} " \
                       "(only #{engines.join(', ')} credentials do)")
      end
    end

    sig { params(spec: Contracts::CredentialSpec).returns(T::Array[Problem]) }
    def self.role_problems(spec)
      return [] unless ROLE_ENGINES.include?(spec.engine)

      role!(spec)
      []
    rescue ArgumentError => e
      [problem("role", e.message)]
    end

    sig { params(spec: Contracts::CredentialSpec, in_sandbox: T::Boolean).returns(T::Array[Problem]) }
    def self.engine_problems(spec, in_sandbox)
      case spec.engine
      when "kv" then kv_problems(spec)
      when "kubernetes" then kubernetes_problems(spec)
      when "aws" then aws_problems(spec)
      when "database" then database_problems(spec, in_sandbox)
      else github_problems(spec) # the last of SUPPORTED; `problems` refuses any other engine first
      end
    end

    sig { params(spec: Contracts::CredentialSpec).returns(T::Array[Problem]) }
    def self.kv_problems(spec)
      path = spec.path
      message = path.nil? ? "needs a path" : VaultKv.error(path)
      message.nil? ? [] : [problem("path", "kv credential #{spec.name} #{message}")]
    end

    sig { params(spec: Contracts::CredentialSpec).returns(T::Array[Problem]) }
    def self.kubernetes_problems(spec)
      namespace = spec.namespace
      if namespace.nil?
        return [problem("namespace", "kubernetes credential #{spec.name} needs a namespace (Vault issues the " \
                                     "service account token in it)")]
      end
      cluster = spec.cluster
      out = []
      unless K8S_NAMESPACE.match?(namespace)
        out << problem("namespace", "kubernetes credential #{spec.name} namespace #{namespace.inspect} is not a " \
                                    "Kubernetes namespace name")
      end
      unless cluster.nil? || K8S_NAMESPACE.match?(cluster)
        out << problem("cluster", "kubernetes credential #{spec.name} cluster #{cluster.inspect} is not a valid " \
                                  "cluster name (a DNS label)")
      end
      out
    end

    sig { params(spec: Contracts::CredentialSpec).returns(T::Array[Problem]) }
    def self.aws_problems(spec)
      out = []
      unless AWS_TTL_SECONDS.cover?(spec.ttl_seconds)
        out << problem("ttl", "aws credential #{spec.name} ttl must be 15m to 1h (STS session length), " \
                              "not #{spec.ttl_seconds}s")
      end
      region = spec.region
      unless region.nil? || AWS_REGION.match?(region)
        out << problem("region", "aws credential #{spec.name} region #{region.inspect} is not an AWS region")
      end
      out
    end

    sig { params(spec: Contracts::CredentialSpec, in_sandbox: T::Boolean).returns(T::Array[Problem]) }
    def self.database_problems(spec, in_sandbox)
      target = spec.target
      if target.nil?
        return [] unless in_sandbox

        return [problem("target", "database credential #{spec.name} is bound to a server or script and needs a " \
                                  "target (postgres://host:port/dbname)")]
      end
      Schema::DatabaseTrigger.target_errors(target).map { |m| problem("target", "database credential #{spec.name} #{m}") }
    end

    sig { params(spec: Contracts::CredentialSpec).returns(T::Array[Problem]) }
    def self.github_problems(spec)
      repo_problems(spec) + permission_problems(spec)
    end

    sig { params(spec: Contracts::CredentialSpec).returns(T::Array[Problem]) }
    def self.repo_problems(spec)
      if spec.repos.empty?
        return [problem("repos", "github credential #{spec.name} needs repos; a token for every repository " \
                                 "of the installation is never issued")]
      end
      bad = spec.repos.grep_v(GITHUB_REPO)
      return [problem("repos", "github credential #{spec.name} repos must be owner/name: #{bad.join(', ')}")] if
        bad.any?

      owners = spec.repos.map { |r| r.split("/").first.to_s.downcase }.uniq
      return [] if owners.size == 1

      [problem("repos", "github credential #{spec.name} names repos of #{owners.size} owners " \
                        "(#{owners.join(', ')}); one token covers one installation, " \
                        "so declare one credential per owner")]
    end

    sig { params(spec: Contracts::CredentialSpec).returns(T::Array[Problem]) }
    def self.permission_problems(spec)
      if spec.permissions.empty?
        return [problem("permissions", "github credential #{spec.name} needs permissions; a token with every " \
                                       "permission of the app is never issued")]
      end
      spec.permissions.flat_map do |name, access|
        out = []
        unless GITHUB_PERMISSIONS.include?(name)
          out << problem("permissions", "github credential #{spec.name}: #{name} is not a repository permission")
        end
        unless GITHUB_ACCESS.include?(access)
          out << problem("permissions", "github credential #{spec.name}: #{name} must be read or write, " \
                                        "not #{access.inspect}")
        end
        out
      end
    end

    private_class_method :problem, :foreign_fields, :role_problems, :engine_problems, :kv_problems,
                         :kubernetes_problems, :aws_problems, :database_problems, :github_problems, :repo_problems,
                         :permission_problems
  end
end

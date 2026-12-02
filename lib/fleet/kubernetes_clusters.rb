# typed: strict
# frozen_string_literal: true

require "json"
require "uri"
require "sorbet-runtime"

module Fleet
  # The Kubernetes clusters the platform reaches, by name: each one's API server URL and the
  # CA that signs its serving certificate (ADR-0011, design §10). A kubernetes credential
  # names its cluster (`cluster:`, default `default`); Vault's kubernetes secrets engine
  # returns only a service account token, so the address and CA are platform config:
  #
  #   FLEET_K8S_CLUSTERS={"default": {"server": "https://10.0.0.1:443", "ca_file": "/etc/fleet/k8s/default.crt"},
  #                       "eu-prod": {"server": "https://eu.k8s.internal", "ca_data": "<base64 PEM>"}}
  #
  # rendered from deploy/platform/values.yaml `kubernetes.clusters`. Without it,
  # FLEET_K8S_SERVER and FLEET_K8S_CA_FILE describe the default cluster alone (the sandbox's
  # older settings). A cluster without a CA is verified against the system trust store.
  class KubernetesClusters
    extend T::Sig

    class Error < StandardError; end

    class Cluster < T::Struct
      const :name, String
      const :server, String
      const :ca_file, T.nilable(String), default: nil
      # Base64-encoded PEM, as a kubeconfig's certificate-authority-data.
      const :ca_data, T.nilable(String), default: nil
    end

    ENV_VAR = "FLEET_K8S_CLUSTERS"
    SERVER_ENV = "FLEET_K8S_SERVER"
    CA_ENV = "FLEET_K8S_CA_FILE"
    DEFAULT = "default"

    sig { returns(T::Hash[String, Cluster]) }
    attr_reader :clusters

    sig { params(clusters: T::Hash[String, Cluster]).void }
    def initialize(clusters)
      @clusters = clusters
    end

    # Raises Error for malformed configuration; an environment with neither variable has no
    # clusters.
    sig { params(env: T::Hash[String, String]).returns(KubernetesClusters) }
    def self.from_env(env)
      raw = env[ENV_VAR].to_s
      new(raw.empty? ? legacy(env) : parse(raw))
    end

    sig { params(raw: String).returns(T::Hash[String, Cluster]) }
    def self.parse(raw)
      data = JSON.parse(raw)
      raise Error, "#{ENV_VAR} must be a JSON object of cluster name => settings" unless data.is_a?(Hash)

      data.to_h { |name, settings| [name.to_s, cluster(name.to_s, settings)] }
    rescue JSON::ParserError => e
      raise Error, "#{ENV_VAR} is not valid JSON: #{e.message}"
    end

    sig { params(name: String, settings: T.untyped).returns(Cluster) }
    def self.cluster(name, settings)
      raise Error, "#{ENV_VAR}: cluster #{name} must be an object" unless settings.is_a?(Hash)

      server = settings["server"].to_s
      raise Error, "#{ENV_VAR}: cluster #{name} needs an http(s) server URL" unless server.match?(%r{\Ahttps?://\S+\z})

      ca_file = settings["ca_file"]&.to_s
      ca_data = settings["ca_data"]&.to_s
      raise Error, "#{ENV_VAR}: cluster #{name} takes ca_file or ca_data, not both" if ca_file && ca_data

      Cluster.new(name: name, server: server.chomp("/"), ca_file: ca_file, ca_data: ca_data)
    end

    sig { params(env: T::Hash[String, String]).returns(T::Hash[String, Cluster]) }
    def self.legacy(env)
      server = env[SERVER_ENV].to_s
      return {} if server.empty?

      { DEFAULT => cluster(DEFAULT, { "server" => server, "ca_file" => env[CA_ENV] }.compact) }
    end

    sig { returns(T::Boolean) }
    def empty?
      @clusters.empty?
    end

    sig { params(name: String).returns(T.nilable(Cluster)) }
    def find(name)
      @clusters[name]
    end

    sig { params(name: String).returns(Cluster) }
    def fetch(name)
      find(name) || raise(Error, "cluster #{name} is not configured on this platform " \
                                 "(known: #{@clusters.keys.sort.join(', ').then { |k| k.empty? ? 'none' : k }})")
    end
  end
end

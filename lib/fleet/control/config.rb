# typed: strict
# frozen_string_literal: true

require "yaml"
require "sorbet-runtime"
require "fleet/appa_identity"

module Fleet
  module Control
    # Runtime configuration for the control worker and the local runner. Values come from
    # the process environment plus the platform values file (deploy/platform/values.yaml),
    # which carries the per-cluster facts the design keeps out of code: the RuntimeClass
    # mapping, the sidecar image, the scratch medium.
    class Config < T::Struct
      extend T::Sig

      DEFAULT_PASSTHROUGH = %w[HTTP_PROXY HTTPS_PROXY NO_PROXY SSL_CERT_FILE].freeze
      DEFAULT_VALUES_PATH = T.let(File.expand_path("../../../deploy/platform/values.yaml", __dir__), String)
      DEFAULT_SANDBOX_BIN = T.let(File.expand_path("../../../bin/fleet-sandbox", __dir__), String)
      DEFAULT_SANDBOX_IMAGE = "ghcr.io/fleet/sandbox-base:latest"
      # OpenAPPA v0.38.1's runtime image, pinned by its index digest (the build provenance
      # names commit 790a2de; deploy/platform/values.yaml carries the same reference).
      DEFAULT_APPA_IMAGE = "europe-west1-docker.pkg.dev/friendly-path-465518-r6/appa-public/appa-runtime:v0.38.1" \
                           "@sha256:6f41d54852b06a87c786ab4a81be9f63e9b5cd18980225a590f07e36f1eac53d"

      const :sandbox_mode, String, default: "local" # local | kubernetes
      const :sandbox_root, String, default: "/tmp/fleet-sandboxes"
      const :sandbox_bin, String, default: DEFAULT_SANDBOX_BIN
      const :temporal_address, String, default: "localhost:7233"
      const :temporal_namespace, String, default: "default"
      const :vault_address, T.nilable(String), default: nil
      const :vault_token, T.nilable(String), default: nil
      const :appa_runtime_url, T.nilable(String), default: nil
      const :env_passthrough, T::Array[String], default: DEFAULT_PASSTHROUGH
      const :kube_context, T.nilable(String), default: nil
      const :kube_namespace, String, default: "fleet-sandboxes"
      const :kubectl, String, default: "kubectl"
      const :strong_runtime_class, T.nilable(String), default: nil
      const :scratch_medium, String, default: "Memory"
      const :sandbox_image, String, default: DEFAULT_SANDBOX_IMAGE
      const :appa_runtime_image, String, default: DEFAULT_APPA_IMAGE
      const :service_account_prefix, String, default: "fleet-run-"
      const :platform_egress, T::Array[String], default: []
      const :ready_timeout_seconds, Integer, default: 120
      const :reaper_grace_seconds, Integer, default: 600
      # Milliseconds a run may stay `pending` before the reaper asks Temporal about it.
      const :reaper_pending_grace_ms, Integer, default: 600_000
      # The gateway's trigger dedupe window; the reaper prunes receipts older than this.
      const :trigger_dedupe_hours, Integer, default: 168
      # How long a finished run's live stream rows are kept (design §17); findings and the
      # transcript stay.
      const :stream_retention_hours, Integer, default: 72
      const :database_url, T.nilable(String), default: nil
      # Where database pollers deliver events, and the gateway's `database` source secret.
      const :gateway_url, T.nilable(String), default: nil
      const :database_trigger_secret, T.nilable(String), default: nil
      # The gateway's `queue` source secret: queue consumers (design §7.5) run only with it.
      const :queue_trigger_secret, T.nilable(String), default: nil
      # How often the queue consumers re-read the registry for queue triggers, in seconds.
      const :queue_sync_seconds, Integer, default: 60
      # The gateway's `appa` source secret; signs each sandbox's OpenAPPA authority token
      # (Fleet::AppaIdentity.run_token), which the sandbox's authority relay presents to the
      # gateway. Unset: no token, so the relay answers every consult 503 (no answer: the
      # call stays blocked).
      const :appa_authority_secret, T.nilable(String), default: nil
      # Where a sandbox's authority relay forwards consults: FLEET_APPA_AUTHORITY_URL, else
      # FLEET_GATEWAY_URL + /appa/authority.
      const :appa_authority_url, T.nilable(String), default: nil
      # The control plane's credential broker a sandbox asks for GitHub tokens
      # (Fleet::GithubApp): FLEET_CREDENTIAL_BROKER_URL, else FLEET_GATEWAY_URL.
      const :credential_broker_url, T.nilable(String), default: nil
      # Where the platform tool service mounts are served (`<url>/<name>`), when the plan's
      # default (Controller::Config::PLATFORM_MCP_BASE_URL) is not it: FLEET_PLATFORM_MCP_URL.
      const :platform_mcp_url, T.nilable(String), default: nil

      sig { returns(T::Boolean) }
      def gateway?
        !gateway_url.nil? && !database_trigger_secret.nil?
      end

      sig { returns(T::Boolean) }
      def queue_triggers?
        !gateway_url.nil? && !queue_trigger_secret.nil?
      end

      sig { returns(T::Boolean) }
      def vault?
        !vault_address.nil? && !vault_token.nil?
      end

      # Builds a config from the environment. `values_path` defaults to FLEET_PLATFORM_VALUES
      # or deploy/platform/values.yaml; a missing file leaves the platform defaults in place.
      sig { params(env: T::Hash[String, T.nilable(String)], values_path: T.nilable(String)).returns(Config) }
      def self.from_env(env, values_path: nil)
        values = load_values(values_path || env["FLEET_PLATFORM_VALUES"] || DEFAULT_VALUES_PATH)
        sandbox = values.fetch("sandbox", {})
        control = values.fetch("control", {})
        config = new(**process_settings(env, control), **platform_settings(env, sandbox),
                     reaper_grace_seconds: Integer(env["FLEET_REAPER_GRACE_SECONDS"] ||
                                                   control["reaperGraceSeconds"] || 600),
                     reaper_pending_grace_ms: Integer(env["FLEET_REAPER_PENDING_GRACE_MS"] ||
                                                      control["reaperPendingGraceMs"] || 600_000),
                     trigger_dedupe_hours: Integer(env["FLEET_TRIGGER_DEDUPE_HOURS"] || 168),
                     stream_retention_hours: Integer(env["FLEET_STREAM_RETENTION_HOURS"] || 72),
                     queue_sync_seconds: Integer(env["FLEET_QUEUE_SYNC_SECONDS"] || 60))
        separate_namespaces!(config, values.dig("serviceAccounts", "namespace"))
        config
      end

      # Sandbox pods must not share the platform's namespace: a pod there could name a
      # platform service account and the EKS webhook would hand it that account's AWS role
      # (design §10, "Platform identity").
      sig { params(config: Config, platform_namespace: T.nilable(String)).void }
      def self.separate_namespaces!(config, platform_namespace)
        return unless platform_namespace == config.kube_namespace

        raise ArgumentError, "sandbox namespace #{config.kube_namespace.inspect} is the platform's own " \
                             "(serviceAccounts.namespace); sandboxes need a namespace of their own so they cannot " \
                             "run as a platform service account and inherit its AWS role"
      end

      # Settings that belong to the process: addresses, credentials, local paths.
      sig { params(env: T::Hash[String, T.nilable(String)], control: T::Hash[String, T.untyped]).returns(T::Hash[Symbol, T.untyped]) }
      def self.process_settings(env, control)
        {
          sandbox_mode: env["FLEET_SANDBOX_MODE"] || control["sandboxMode"] || "local",
          sandbox_root: env["FLEET_SANDBOX_ROOT"] || "/tmp/fleet-sandboxes",
          sandbox_bin: env["FLEET_SANDBOX_BIN"] || DEFAULT_SANDBOX_BIN,
          temporal_address: env["TEMPORAL_ADDRESS"] || "localhost:7233",
          temporal_namespace: env["TEMPORAL_NAMESPACE"] || "default",
          vault_address: env["VAULT_ADDR"],
          vault_token: env["VAULT_TOKEN"],
          appa_runtime_url: env["APPA_RUNTIME_URL"],
          env_passthrough: passthrough_from(env["FLEET_SANDBOX_ENV_PASSTHROUGH"]),
          kube_context: env["KUBE_CONTEXT"],
          kubectl: env["KUBECTL"] || "kubectl",
          ready_timeout_seconds: Integer(env["FLEET_SANDBOX_READY_TIMEOUT"] || 120),
          database_url: env["DATABASE_URL"],
          gateway_url: env["FLEET_GATEWAY_URL"],
          database_trigger_secret: env["FLEET_DATABASE_TRIGGER_SECRET"],
          queue_trigger_secret: env["FLEET_QUEUE_TRIGGER_SECRET"],
          appa_authority_secret: env["FLEET_APPA_AUTHORITY_SECRET"],
          appa_authority_url: env["FLEET_APPA_AUTHORITY_URL"] ||
            env["FLEET_GATEWAY_URL"]&.then { |url| "#{url.chomp('/')}#{AppaIdentity::AUTHORITY_PATH}" },
          credential_broker_url: env["FLEET_CREDENTIAL_BROKER_URL"] || env["FLEET_GATEWAY_URL"],
          platform_mcp_url: env["FLEET_PLATFORM_MCP_URL"]
        }
      end

      # Settings that describe the cluster, from the `sandbox:` block of the values file.
      sig { params(env: T::Hash[String, T.nilable(String)], sandbox: T::Hash[String, T.untyped]).returns(T::Hash[Symbol, T.untyped]) }
      def self.platform_settings(env, sandbox)
        {
          kube_namespace: env["KUBE_NAMESPACE"] || sandbox["namespace"] || "fleet-sandboxes",
          strong_runtime_class: sandbox.dig("runtimeClasses", "strong", "runtimeClassName"),
          scratch_medium: sandbox.dig("scratch", "medium") || "Memory",
          sandbox_image: sandbox["image"] || DEFAULT_SANDBOX_IMAGE,
          appa_runtime_image: sandbox["appaRuntimeImage"] || DEFAULT_APPA_IMAGE,
          service_account_prefix: sandbox["serviceAccountPrefix"] || "fleet-run-",
          platform_egress: Array(sandbox["platformEgress"])
        }
      end

      # Comma-separated env names the sandbox inherits from the control process.
      sig { params(raw: T.nilable(String)).returns(T::Array[String]) }
      def self.passthrough_from(raw)
        return DEFAULT_PASSTHROUGH if raw.nil?

        raw.split(",").map(&:strip).reject(&:empty?)
      end

      sig { params(path: String).returns(T::Hash[String, T.untyped]) }
      def self.load_values(path)
        return {} unless File.file?(path)

        YAML.safe_load_file(path) || {}
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/appa_identity"
require "fleet/aws_credentials/fetcher"
require "fleet/contracts"
require "fleet/control/config"
require "fleet/telemetry"

module Fleet
  module Control
    module Sandbox
      # The environment contract between control and the sandbox worker. Both backends
      # deliver exactly these names; only the transport differs.
      module Environment
        extend T::Sig

        BUNDLE_DIR = "/bundle"
        # The run's bearer for the platform tool service mounts (ADR-0011).
        MOUNT_TOKEN_ENV = "FLEET_MCP_RUN_TOKEN"
        # Where the platform tool service mounts are served, when not the plan's default.
        PLATFORM_MCP_URL_ENV = "FLEET_PLATFORM_MCP_URL"

        # Non-secret environment for the sandbox process. `bundle_dir` is where the worker
        # finds the extracted bundle (a per-run directory locally, /bundle in a pod).
        sig do
          params(config: Config, input: Contracts::SandboxStartInput, bundle_dir: String,
                 process_env: T::Hash[String, T.nilable(String)], scripts_port: T.nilable(Integer))
            .returns(T::Hash[String, String])
        end
        def self.build(config:, input:, bundle_dir:, process_env: {}, scripts_port: nil)
          env = {
            "FLEET_RUN_ID" => input.run_id,
            "FLEET_TASK_QUEUE" => input.task_queue,
            "FLEET_BUNDLE_DIR" => bundle_dir,
            "FLEET_AGENT" => input.plan.agent.to_s,
            "FLEET_WALLCLOCK_SECONDS" => input.wallclock_seconds.to_s,
            "FLEET_FLOW_ENFORCEMENT" => input.plan.flow_policy.enforcement,
            "TEMPORAL_ADDRESS" => config.temporal_address,
            "TEMPORAL_NAMESPACE" => config.temporal_namespace,
            # A pod's shell gets a network namespace of its own (Sandbox::Shell); a local
            # sandbox's shares the host's, since the host may offer no user namespaces.
            "FLEET_SHELL_NETWORK" => config.sandbox_mode == "kubernetes" ? "isolated" : "host"
          }
          # Local sandboxes share a host, so each binds a free port (0) for its scripts server;
          # pods keep the convention port. The sandbox worker reports the bound URL either way.
          env["FLEET_SCRIPTS_PORT"] = scripts_port.to_s unless scripts_port.nil?
          env.merge(endpoints(config), passthrough(config, process_env))
        end

        # The platform services a sandbox talks to, when configured: Vault, the OpenAPPA
        # runtime and authority, the credential broker, and the tool service mounts.
        sig { params(config: Config).returns(T::Hash[String, String]) }
        def self.endpoints(config)
          {
            "VAULT_ADDR" => config.vault? ? config.vault_address : nil, "APPA_RUNTIME_URL" => config.appa_runtime_url,
            "FLEET_APPA_AUTHORITY_URL" => config.appa_authority_url,
            "FLEET_CREDENTIAL_BROKER_URL" => config.credential_broker_url,
            PLATFORM_MCP_URL_ENV => config.platform_mcp_url
          }.compact
        end

        # Control's tracing settings (Telemetry.sandbox_env) and the configured passthrough
        # names that are set in control's environment. The platform's own AWS identity never
        # reaches a sandbox, whatever the list says: sandboxes get AWS access from Vault
        # (design §10, "Platform identity").
        sig do
          params(config: Config, process_env: T::Hash[String, T.nilable(String)]).returns(T::Hash[String, String])
        end
        def self.passthrough(config, process_env)
          names = config.env_passthrough - AwsCredentials::IDENTITY_ENV
          names.each_with_object(Telemetry.sandbox_env(process_env)) do |name, out|
            value = process_env[name]
            out[name] = value unless value.nil?
          end
        end

        # Secret environment: the run's Vault token, the run's bearer for the platform tool
        # service mounts, and the run's OpenAPPA authority token, which the sandbox worker's
        # authority relay presents to the gateway.
        sig do
          params(token: T.nilable(String), appa_token: T.nilable(String), mount_token: T.nilable(String))
            .returns(T::Hash[String, String])
        end
        def self.secrets(token, appa_token: nil, mount_token: nil)
          { "VAULT_TOKEN" => token, MOUNT_TOKEN_ENV => mount_token, AppaIdentity::TOKEN_ENV => appa_token }.compact
        end

        # The run's authority token, in both modes: the relay runs in the sandbox worker,
        # which is per run even when local sandboxes share one runtime.
        sig { params(config: Config, run_id: String).returns(T.nilable(String)) }
        def self.appa_token(config, run_id)
          secret = config.appa_authority_secret
          return nil if secret.nil?

          AppaIdentity.run_token(secret, run_id)
        end
      end
    end
  end
end

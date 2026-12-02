# typed: strict
# frozen_string_literal: true

require "fileutils"
require "time"
require "logger"
require "sorbet-runtime"
require "temporalio/client"
require "temporalio/worker"
require "fleet/contracts"
require "fleet/sandbox/activities"
require "fleet/sandbox/appa/client"
require "fleet/sandbox/appa/relay"
require "fleet/sandbox/bundle"
require "fleet/sandbox/credentials"
require "fleet/sandbox/invoke"
require "fleet/sandbox/mcp_clients"
require "fleet/sandbox/outputs"
require "fleet/sandbox/scripts_server"
require "fleet/telemetry"
require "fleet/sandbox/shell"

module Fleet
  module Sandbox
    # The in-pod sandbox agent (design §9.1): a Temporal worker on `sandbox-<run_id>` that
    # serves `tool.invoke` and `tool.read_more`, hosts the agent-local scripts MCP server
    # over streamable HTTP on 127.0.0.1:18790/mcp, opens MCP clients lazily, renders
    # credentials from Vault at use, and talks to the appa-runtime sidecar.
    #
    # Environment:
    #   FLEET_RUN_ID, FLEET_BUNDLE_DIR (required)      FLEET_PLAN_JSON (optional plan override)
    #   TEMPORAL_ADDRESS (localhost:7233)               TEMPORAL_NAMESPACE (default)
    #   TEMPORAL_API_KEY (optional, implies TLS)        APPA_RUNTIME_URL (http://127.0.0.1:18787)
    #   FLEET_FLOW_ENFORCEMENT observe|enforce (default: the plan's flow_policy.enforcement)
    #   VAULT_ADDR / VAULT_TOKEN (credentials at use)   FLEET_SCRIPTS_PORT (18790)
    #   FLEET_SCRATCH_DIR (/tmp/fleet)
    #   FLEET_MCP_RUN_TOKEN: the run's bearer for the platform tool service mounts, which
    #     FLEET_PLATFORM_MCP_URL serves when set (ADR-0011)
    #   FLEET_APPA_AUTHORITY_URL, FLEET_APPA_AUTHORITY_TOKEN: where the authority relay
    #     forwards OpenAPPA consults and the run's bearer token (Appa::Relay); when the
    #     plan's flow policy names any authority, the relay listens on
    #     FLEET_APPA_RELAY_HOST:FLEET_APPA_RELAY_PORT (127.0.0.1:18788) while a remedy runs,
    #     so local sandboxes sharing a host take turns on the port.
    class Worker
      extend T::Sig

      class Error < StandardError; end

      class Config < T::Struct
        const :run_id, String
        const :bundle_dir, String
        const :plan_json, T.nilable(String), default: nil
        const :temporal_address, String, default: "localhost:7233"
        const :temporal_namespace, String, default: "default"
        const :temporal_api_key, T.nilable(String), default: nil
        const :appa_url, String, default: "http://127.0.0.1:18787"
        const :enforcement, T.nilable(String), default: nil
        const :scripts_port, Integer, default: ScriptsServer::DEFAULT_PORT
        const :scratch_dir, String, default: "/tmp/fleet"
        const :ready_file, T.nilable(String), default: nil # FLEET_READY_FILE: touched once polling starts
        const :authority_url, T.nilable(String), default: nil
        const :authority_token, T.nilable(String), default: nil
        const :relay_host, String, default: "127.0.0.1"
        const :relay_port, Integer, default: AppaIdentity::RELAY_PORT

        extend T::Sig

        sig { params(env: T::Hash[String, String]).returns(Config) }
        def self.from_env(env)
          run_id = env["FLEET_RUN_ID"]
          bundle_dir = env["FLEET_BUNDLE_DIR"]
          raise Error, "FLEET_RUN_ID and FLEET_BUNDLE_DIR are required" if run_id.nil? || bundle_dir.nil?

          new(run_id: run_id, bundle_dir: bundle_dir, plan_json: env["FLEET_PLAN_JSON"],
              temporal_address: env.fetch("TEMPORAL_ADDRESS", "localhost:7233"),
              temporal_namespace: env.fetch("TEMPORAL_NAMESPACE", "default"),
              temporal_api_key: env["TEMPORAL_API_KEY"],
              appa_url: env.fetch("APPA_RUNTIME_URL", "http://127.0.0.1:18787"),
              enforcement: env["FLEET_FLOW_ENFORCEMENT"],
              scripts_port: env.fetch("FLEET_SCRIPTS_PORT", ScriptsServer::DEFAULT_PORT.to_s).to_i,
              scratch_dir: env.fetch("FLEET_SCRATCH_DIR", "/tmp/fleet"),
              ready_file: env["FLEET_READY_FILE"],
              authority_url: env["FLEET_APPA_AUTHORITY_URL"], authority_token: env[AppaIdentity::TOKEN_ENV],
              relay_host: env.fetch("FLEET_APPA_RELAY_HOST", "127.0.0.1"),
              relay_port: Integer(env.fetch("FLEET_APPA_RELAY_PORT", AppaIdentity::RELAY_PORT.to_s)))
        end
      end

      MOUNT_TOKEN_ENV = "FLEET_MCP_RUN_TOKEN"
      SHELL_NETWORK_ENV = "FLEET_SHELL_NETWORK"
      PLATFORM_MCP_URL_ENV = "FLEET_PLATFORM_MCP_URL"
      PASSTHROUGH_ENV = %w[PATH HOME LANG GEM_HOME GEM_PATH PYTHONPATH FLEET_PYTHON FLEET_PYTHON_SDK].freeze

      sig { returns(Config) }
      attr_reader :config

      sig { returns(Bundle) }
      attr_reader :bundle

      sig { params(config: Config, env: T::Hash[String, String], logger: Logger).void }
      def initialize(config, env: ENV.to_h, logger: Logger.new($stderr))
        @config = config
        @env = env
        @logger = logger
        @bundle = T.let(Bundle.load(config.bundle_dir, plan_json: config.plan_json), Bundle)
        @scripts_host = T.let(nil, T.nilable(Fleet::MCP::HttpHost))
        @mcp = T.let(nil, T.nilable(McpClients))
        @relay = T.let(nil, T.nilable(Appa::Relay))
      end

      sig { returns(String) }
      def task_queue
        "sandbox-#{@config.run_id}"
      end

      sig { returns(Fleet::Contracts::RunPlan) }
      def plan
        @bundle.plan
      end

      sig { returns(String) }
      def enforcement
        @config.enforcement || plan.flow_policy.enforcement
      end

      sig { returns(T.nilable(Credentials)) }
      def credentials
        return @credentials if defined?(@credentials)

        @credentials = T.let(nil, T.nilable(Credentials))
        return nil unless @env.key?("VAULT_ADDR")

        @credentials = Credentials.from_env(env: @env, dir: File.join(@config.scratch_dir, "creds"))
      end

      sig { returns(Appa::Client) }
      def appa
        @appa ||= T.let(Appa::Client.new(url: @config.appa_url, enforcement: enforcement, session_id: @config.run_id,
                                         logger: @logger), T.nilable(Appa::Client))
      end

      sig { returns(Outputs) }
      def outputs
        @outputs ||= T.let(Outputs.new(File.join(@config.scratch_dir, "outputs")), T.nilable(Outputs))
      end

      # Starts the scripts server when the plan declares scripts; returns its URL.
      sig { returns(T.nilable(String)) }
      def start_scripts_server
        return nil if @bundle.scripts.empty?

        scripts = ScriptsServer.new(bundle: @bundle, credentials: credentials, logger: @logger, env: @env,
                                    scratch_dir: File.join(@config.scratch_dir, "scripts"))
        host = scripts.http_host(port: @config.scripts_port).start
        @scripts_host = host
        host.url
      end

      # The plan's MCP servers plus the local scripts server. The worker owns that server, so
      # its real URL (the bound port can differ from the plan's convention) replaces whatever
      # the plan declared under the same name.
      sig { params(scripts_url: T.nilable(String)).returns(T::Array[Fleet::Contracts::McpServerSpec]) }
      def mcp_servers(scripts_url)
        servers = plan.mcp_servers.reject { |s| s.name == Bundle::SCRIPTS_SERVER }
        return servers if scripts_url.nil?

        servers << Fleet::Contracts::McpServerSpec.new(name: Bundle::SCRIPTS_SERVER, transport: "streamable",
                                                       url: scripts_url)
      end

      sig { returns(McpClients) }
      def mcp
        @mcp ||= McpClients.new(servers: mcp_servers(start_scripts_server), base_env: @env.slice(*PASSTHROUGH_ENV),
                                credential_value: credential_value, mount_token: @env[MOUNT_TOKEN_ENV],
                                platform_url: @env[PLATFORM_MCP_URL_ENV], logger: @logger)
      end

      sig { returns(Invoke) }
      def invoke
        shell = Shell.new(policy: plan.cli_policy, scratch_dir: File.join(@config.scratch_dir, "shell"),
                          network: @env.fetch(SHELL_NETWORK_ENV, Shell::HOST))
        Invoke.new(appa: appa, mcp: mcp, shell: shell, outputs: outputs, relay: relay,
                   markers_dir: File.join(@config.scratch_dir, "calls"), logger: @logger)
      end

      # The authority relay when the plan's flow policy names an authority (only then does
      # its appa.toml bind one). It listens only while a remedy runs (Appa::Relay#hold).
      sig { returns(T.nilable(Appa::Relay)) }
      def relay
        return nil if plan.flow_policy.authorities.empty?

        @relay ||= Appa::Relay.new(target: @config.authority_url, token: @config.authority_token,
                                   host: @config.relay_host, port: @config.relay_port, logger: @logger)
      end

      sig { returns(T::Array[Temporalio::Activity::Definition]) }
      def activities
        hooks = BuiltinHooks.new(appa)
        [Activities::ToolInvoke.new(invoke), Activities::ToolReadMore.new(outputs), Activities::TurnEnd.new(appa),
         Activities::BuiltinCall.new(hooks), Activities::BuiltinResult.new(hooks)]
      end

      sig { returns(Temporalio::Client) }
      def temporal_client
        api_key = @config.temporal_api_key
        auth = api_key.nil? ? {} : { api_key: api_key, tls: true }
        Temporalio::Client.connect(@config.temporal_address, @config.temporal_namespace,
                                   interceptors: Telemetry.temporal_interceptors, **auth)
      end

      # Tells the control plane's local backend the worker is polling (design §9.1: the file is
      # a courtesy; pods use Temporal's own readiness). No-op without FLEET_READY_FILE.
      sig { void }
      def signal_ready
        path = @config.ready_file
        return if path.nil?

        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, Time.now.utc.iso8601)
      end

      # Blocks until the worker is shut down (SIGINT/SIGTERM) or the Temporal client fails.
      sig { void }
      def run
        Telemetry.setup(service_name: "fleet-sandbox", env: @env)
        worker = Temporalio::Worker.new(client: temporal_client, task_queue: task_queue, activities: activities,
                                        logger: @logger)
        appa.session_start
        @logger.info("sandbox worker #{@config.run_id} polling #{task_queue}")
        signal_ready
        worker.run(shutdown_signals: %w[INT TERM])
      ensure
        shutdown
      end

      sig { void }
      def shutdown
        @mcp&.close
        @scripts_host&.stop
        @relay&.stop
      end

      private

      # The leased value a catalog server's `inject` variable carries (design §9.2).
      sig { returns(T.nilable(T.proc.params(name: String, var: String).returns(String))) }
      def credential_value
        creds = credentials
        return nil if creds.nil?

        ->(name, var) { creds.value_for(T.must(@bundle.credential_specs([name]).first), var) }
      end
    end
  end
end

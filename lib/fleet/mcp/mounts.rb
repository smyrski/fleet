# typed: strict
# frozen_string_literal: true

require "logger"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/tool_tokens"
require "fleet/mcp/http_host"
require "fleet/mcp/run_context"
require "fleet/mcp/service_credentials"
require "fleet/mcp/aws"
require "fleet/mcp/loki"
require "fleet/mcp/notion"
require "fleet/mcp/kubernetes"
require "fleet/mcp/pagerduty"
require "fleet/mcp/prometheus"
require "fleet/github_app"
require "fleet/mcp/github"
require "fleet/mcp/postgres"

module Fleet
  module MCP
    # Platform tool services mounted in the Rails control plane at /mcp/<name> (ADR-0009,
    # ADR-0011). Each server is built from the environment only when its configuration is
    # present, wrapped in a Rack app that answers GET /health and otherwise authenticates
    # the run behind the request: the sandbox presents the run's mount bearer, which control
    # minted at sandbox start (Registry::MountTokens). A bearer that is unknown or revoked,
    # whose run is closed, or whose run's plan has no such tool service is refused with 401.
    # An accepted request reaches the server's tools with a RunContext as the MCP
    # `server_context.auth_info`: the run, its plan's binding and constraints for this server,
    # the tool call id the sandbox sent, and leases under the run's tool token.
    module Mounts
      extend T::Sig

      Builder = T.type_alias { T.proc.params(env: T::Hash[String, String]).returns(::MCP::Server) }
      RackApp = T.type_alias { T.proc.params(env: T::Hash[String, T.untyped]).returns(T.untyped) }

      SERVERS = T.let(
        {
          "aws" => ->(env) { Aws::Server.from_env(env).build },
          "loki" => ->(env) { Loki.from_env(env).server },
          "notion" => ->(env) { Notion.from_env(env, token_required: false).build },
          "kubernetes" => ->(env) { Kubernetes::Server.from_env(env).build },
          "pagerduty" => ->(env) { Pagerduty.from_env(env).build },
          "prometheus" => ->(env) { Prometheus.from_env(env).server },
          "postgres" => ->(env) { Postgres::Server.from_env(env).build },
          "github" => ->(env) { Github.from_env(env).build }
        }.freeze,
        T::Hash[String, Builder]
      )

      CALL_HEADER = "HTTP_X_FLEET_TOOL_CALL"
      TOKEN_HEADER = "HTTP_X_FLEET_APPROVAL_TOKEN"
      KEY_HEADER = "HTTP_X_FLEET_IDEMPOTENCY_KEY"
      AUTH_INFO = "mcp.auth_info"
      CLOSED = T.let([Contracts::RunStatus::SUCCEEDED, Contracts::RunStatus::FAILED, Contracts::RunStatus::CANCELED,
                      Contracts::RunStatus::BUDGET_EXHAUSTED].freeze, T::Array[String])

      @env = T.let(nil, T.nilable(T::Hash[String, String]))
      @logger = T.let(nil, T.nilable(Logger))
      @store = T.let(nil, T.nilable(Registry::Store))
      @credentials = T.let(nil, T.nilable(ServiceCredentials))
      @credentials_built = T.let(false, T::Boolean)

      class << self
        extend T::Sig

        # Environment the mounts are built from; settable so specs and boot code can inject.
        sig { returns(T::Hash[String, String]) }
        def env
          @env || ENV.to_h
        end

        sig { params(env: T.nilable(T::Hash[String, String])).void }
        attr_writer :env

        sig { returns(Logger) }
        def logger
          @logger ||= Logger.new($stderr)
        end

        sig { params(logger: T.nilable(Logger)).void }
        attr_writer :logger

        # The registry the mounts resolve bearers and approvals in.
        sig { returns(Registry::Store) }
        def store
          @store ||= Registry::ActiveRecordStore.new
        end

        sig { params(store: T.nilable(Registry::Store)).void }
        attr_writer :store

        # Leases under the runs' tool tokens, and GitHub tokens from the GitHub App broker when
        # an app is configured; nil without Vault (VAULT_ADDR, VAULT_TOKEN).
        sig { returns(T.nilable(ServiceCredentials)) }
        def credentials
          return @credentials if @credentials_built

          @credentials_built = true
          records = ToolTokens.from_env(env)
          address = env["VAULT_ADDR"]
          @credentials = if records && address
                           ServiceCredentials.new(tool_tokens: records, vault_address: address,
                                                  github: GithubApp.broker(env: env, store: store))
                         end
        end

        sig { params(credentials: T.nilable(ServiceCredentials)).void }
        def credentials=(credentials)
          @credentials = credentials
          @credentials_built = !credentials.nil?
        end

        # name => rack app for every server whose configuration is present.
        sig { returns(T::Hash[String, RackApp]) }
        def configured
          SERVERS.each_with_object({}) do |(name, builder), apps|
            server = begin
              builder.call(env)
            rescue StandardError => e
              logger.info("mcp mount #{name} skipped: #{e.message}")
              next
            end
            apps[name] = rack_app(server, name)
          end
        end

        # Rack app for one server: nothing reaches it without a live run's bearer.
        sig { params(server: ::MCP::Server, name: String).returns(RackApp) }
        def rack_app(server, name)
          transport = HttpHost.transport(server)
          lambda do |rack_env|
            next [200, { "content-type" => "text/plain" }, ["ok"]] if rack_env["PATH_INFO"].to_s == "/health"

            context = authenticate(rack_env, name)
            next [401, { "content-type" => "application/json" }, [%({"error":"unauthorized"})]] if context.nil?

            rack_env[AUTH_INFO] = context
            transport.call(rack_env)
          end
        end

        # The RunContext for the request's bearer, or nil when it is not a live run's
        # bearer for a run whose plan has the tool service `name`.
        sig { params(rack_env: T::Hash[String, T.untyped], name: String).returns(T.nilable(RunContext)) }
        def authenticate(rack_env, name)
          presented = bearer(rack_env)
          record = presented && store.mount_tokens.resolve(presented)
          return nil if record.nil? || record.plan.mcp_servers.none? { |s| s.name == name && s.service }

          run = store.get_run(record.run_id)
          return nil if run.nil? || CLOSED.include?(run.status)

          RunContext.new(run_id: record.run_id, server: name, plan: record.plan, call: call_info(rack_env),
                         store: store, credentials: credentials)
        end

        # The call's identity the sandbox sent: the tool call id, its single-use approval token
        # and the activity's idempotency key (an empty header counts as none).
        sig { params(rack_env: T::Hash[String, T.untyped]).returns(RunContext::CallInfo) }
        def call_info(rack_env)
          value = ->(header) { rack_env[header].to_s.then { |v| v.empty? ? nil : v } }
          RunContext::CallInfo.new(id: value.call(CALL_HEADER), approval_token: value.call(TOKEN_HEADER),
                                   idempotency_key: value.call(KEY_HEADER))
        end

        # The request's bearer token, or nil when it carries none.
        sig { params(rack_env: T::Hash[String, T.untyped]).returns(T.nilable(String)) }
        def bearer(rack_env)
          scheme, presented = rack_env["HTTP_AUTHORIZATION"].to_s.split(" ", 2)
          token = presented.to_s.strip
          scheme&.casecmp?("bearer") && !token.empty? ? token : nil
        end
      end
    end
  end
end

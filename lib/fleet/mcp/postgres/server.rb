# typed: strict
# frozen_string_literal: true

require "yaml"
require "pg"
require "sorbet-runtime"
require "mcp"
require "fleet/version"
require "fleet/mcp/run_context"
require "fleet/mcp/service_credentials"
require "fleet/mcp/postgres/scope"
require "fleet/mcp/postgres/database"
require "fleet/mcp/postgres/shape"
require "fleet/mcp/postgres/reads"
require "fleet/mcp/postgres/monitor"
require "fleet/mcp/postgres/writes"

module Fleet
  module MCP
    module Postgres
      # The `postgres` platform tool service (ADR-0011 §2), mounted at /mcp/postgres. It
      # serves runs only: every call comes with the run's RunContext (Mounts), is checked
      # against the run's plan, and runs as the per-run database user the plan's bound
      # credential leases (Vault's database engine, design §10), against that credential's
      # target. Tool names, descriptions and input schemas are the catalog entry's
      # (lib/fleet/controller/catalog/postgres.yaml); the schemas accept extra arguments
      # because pinned ones are injected.
      class Server
        extend T::Sig

        CATALOG = T.let(File.expand_path("../../controller/catalog/postgres.yaml", __dir__), String)
        READS = %w[query explain tables describe_table].freeze
        MONITOR = %w[activity locks slow_queries replication].freeze
        # Always need this call's approval token, whatever the credential and the agent's
        # exceptions (the catalog makes them destructive, which no agent can except).
        ALWAYS_APPROVED = %w[terminate_backend execute].freeze

        sig { returns(Database) }
        attr_reader :database

        sig { params(database: Database).void }
        def initialize(database:)
          @database = database
        end

        # Builds the server from FLEET_PG_HOSTS (required: the database hosts the service may
        # connect to, comma separated, host or host:port, `*.` for any subdomain),
        # FLEET_PG_MAX_BYTES, FLEET_PG_CONNECT_TIMEOUT_SECONDS, FLEET_PG_STATEMENT_TIMEOUT_MS,
        # FLEET_PG_LOCK_TIMEOUT_MS and FLEET_PG_IDLE_TIMEOUT_MS.
        sig { params(env: T::Hash[String, String]).returns(Server) }
        def self.from_env(env)
          hosts = env["FLEET_PG_HOSTS"].to_s.split(",").map(&:strip).reject(&:empty?)
          raise Error, "FLEET_PG_HOSTS is required (the database hosts the postgres service may reach)" if hosts.empty?

          number = ->(name, default) { Integer(env.fetch(name, default.to_s), 10) }
          settings = Database::Settings.new(
            hosts: hosts, max_bytes: number.call("FLEET_PG_MAX_BYTES", 32_768),
            connect_timeout_s: number.call("FLEET_PG_CONNECT_TIMEOUT_SECONDS", 10),
            statement_timeout_ms: number.call("FLEET_PG_STATEMENT_TIMEOUT_MS", 30_000),
            lock_timeout_ms: number.call("FLEET_PG_LOCK_TIMEOUT_MS", 5_000),
            idle_timeout_ms: number.call("FLEET_PG_IDLE_TIMEOUT_MS", 60_000)
          )
          new(database: Database.new(settings: settings))
        end

        # The catalog entry's tools: name => [description, input schema].
        sig { returns(T::Hash[String, [String, T::Hash[String, T.untyped]]]) }
        def self.catalog_tools
          spec = YAML.safe_load_file(CATALOG, aliases: false).fetch("spec")
          spec.fetch("tools").to_h do |name, tool|
            schema = tool.fetch("input_schema").except("additionalProperties")
            [name, [tool.fetch("description").to_s.strip, schema]]
          end
        end

        sig { returns(::MCP::Server) }
        def build
          server = self
          tools = Server.catalog_tools.map do |name, (description, schema)|
            ::MCP::Tool.define(name: name, description: description,
                               input_schema: schema) do |server_context: nil, **args|
              server.respond(name, server_context, args)
            end
          end
          ::MCP::Server.new(name: "postgres", version: Fleet::VERSION, tools: tools)
        end

        # One tool call: refused or failed calls answer as tool errors, never transport errors.
        sig { params(tool: String, server_context: T.untyped, args: T::Hash[T.untyped, T.untyped]).returns(::MCP::Tool::Response) }
        def respond(tool, server_context, args)
          context = RunContext.require!(server_context)
          scope = Scope.new(context: context, tool: tool, args: args)
          scope.check!
          context.consume_approval!(tool, args) if ALWAYS_APPROVED.include?(tool)
          text = begin
            dispatch(tool, scope)
          rescue PG::Error => e
            raise Error, Database.message(scope, e)
          end
          ::MCP::Tool::Response.new([{ type: "text", text: Shape.cap(text, @database.settings.max_bytes) }])
        rescue Error, RunContext::Refused, Lease::Error, ArgumentError, TypeError => e
          ::MCP::Tool::Response.new([{ type: "text", text: e.message }], error: true)
        end

        sig { params(tool: String, scope: Scope).returns(String) }
        def dispatch(tool, scope)
          if READS.include?(tool)
            Reads.new(database: @database, scope: scope).public_send(tool)
          elsif MONITOR.include?(tool)
            Monitor.new(database: @database, scope: scope).public_send(tool)
          else
            Writes.new(database: @database, scope: scope).public_send(tool)
          end
        end
      end
    end
  end
end

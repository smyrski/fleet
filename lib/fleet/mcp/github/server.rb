# typed: strict
# frozen_string_literal: true

require "yaml"
require "sorbet-runtime"
require "mcp"
require "fleet/version"
require "fleet/mcp/run_context"
require "fleet/mcp/service_credentials"
require "fleet/mcp/github/client"
require "fleet/mcp/github/scope"
require "fleet/mcp/github/shape"
require "fleet/mcp/github/reads"
require "fleet/mcp/github/writes"
require "fleet/mcp/github/request"

module Fleet
  module MCP
    module Github
      # The `github` platform tool service (ADR-0011 §2), mounted at /mcp/github. It serves
      # runs only: every call comes with the run's RunContext (Mounts), is checked against the
      # run's plan and the agent's pins, and runs with an installation token the platform's
      # GitHub App broker mints for the credential the plan binds to the tool (read-only for a
      # read). Tool names, descriptions and input schemas are the catalog entry's
      # (lib/fleet/controller/catalog/github.yaml), so the two cannot drift; the schemas accept
      # extra arguments because pinned ones are injected.
      class Server
        extend T::Sig

        CATALOG = T.let(File.expand_path("../../controller/catalog/github.yaml", __dir__), String)
        DEFAULT_MAX_BYTES = 65_536
        READS = T.let({
          "get_pr" => PullReads, "list_prs" => PullReads, "pr_diff" => PullReads,
          "list_commits" => RepoReads, "compare" => RepoReads, "get_file" => RepoReads, "search_code" => RepoReads,
          "list_workflow_runs" => ActivityReads, "get_check_runs" => ActivityReads, "get_issue" => ActivityReads,
          "list_issues" => ActivityReads
        }.freeze, T::Hash[String, T.class_of(Reads)])
        WRITES = %w[comment create_issue add_labels create_pr rerun_workflow merge_pr].freeze
        # Always needs this call's approval token, even with an ungated write credential
        # (destructive in the catalog, which no agent can except).
        ALWAYS_APPROVED = %w[merge_pr].freeze

        sig { params(api: String, max_bytes: Integer).void }
        def initialize(api:, max_bytes: DEFAULT_MAX_BYTES)
          @api = api
          @max_bytes = max_bytes
        end

        # The catalog entry's tools: name => [description, input schema].
        sig { returns(T::Hash[String, [String, T::Hash[String, T.untyped]]]) }
        def self.catalog_tools
          spec = YAML.safe_load_file(CATALOG, aliases: false).fetch("spec")
          spec.fetch("tools").to_h do |name, tool|
            [name, [tool.fetch("description").to_s.strip, tool.fetch("input_schema").except("additionalProperties")]]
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
          ::MCP::Server.new(name: "github", version: Fleet::VERSION, tools: tools)
        end

        # One tool call: refused or failed calls answer as tool errors, never transport errors.
        sig do
          params(tool: String, server_context: T.untyped, args: T::Hash[T.untyped, T.untyped])
            .returns(::MCP::Tool::Response)
        end
        def respond(tool, server_context, args)
          context = RunContext.require!(server_context)
          scope = Scope.new(context: context, tool: tool, args: args, api: @api)
          scope.check!
          context.consume_approval!(tool, scope.args) if ALWAYS_APPROVED.include?(tool)
          ::MCP::Tool::Response.new([{ type: "text", text: Shape.cap(dispatch(tool, scope), @max_bytes) }])
        rescue Error, RunContext::Refused, Lease::Error, ArgumentError, TypeError => e
          ::MCP::Tool::Response.new([{ type: "text", text: e.message }], error: true)
        end

        sig { params(tool: String, scope: Scope).returns(String) }
        def dispatch(tool, scope)
          reads = READS[tool]
          return reads.new(scope).public_send(tool) unless reads.nil?
          return Writes.new(scope).public_send(tool) if WRITES.include?(tool)

          Request.new(scope).call
        end
      end
    end
  end
end

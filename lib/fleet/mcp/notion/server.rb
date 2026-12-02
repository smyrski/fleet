# typed: strict
# frozen_string_literal: true

require "json"
require "mcp"
require "fleet/mcp/run_context"
require "fleet/mcp/notion/template"
require "fleet/mcp/notion/client"

module Fleet
  module MCP
    module Notion
      # Builds the `notion` MCP server: search, get_page, create_writeup, append_section.
      # Tool input schemas for create_writeup are generated from the loaded templates so a
      # missing required section is rejected before anything is written.
      #
      # Mounted in the Rails app at /mcp/notion (ADR-0011), every call comes with the run's
      # RunContext: the call is checked against the run's plan (allowed tool, pinned
      # template), the Notion client uses the run's bound kv credential (catalog inject
      # NOTION_TOKEN), leased here with the run's tool token, and a write-up's platform
      # properties carry the run's id. With no RunContext (stdio, `fleet test`), the client
      # given at construction serves every call.
      class Server
        extend T::Sig

        TOKEN_VAR = "NOTION_TOKEN"

        sig { returns(T::Hash[String, Template]) }
        attr_reader :templates

        sig do
          params(client: T.nilable(Client), templates: T::Hash[String, Template], databases: T::Hash[String, String],
                 platform: T::Hash[String, String], api: String).void
        end
        def initialize(client:, templates:, databases:, platform: {}, api: Client::API)
          @client = client
          @templates = templates
          @databases = databases      # template name => database id
          @platform = platform        # run_id, run_url, trigger: filled into platform properties/provenance
          @api = api
        end

        sig { returns(::MCP::Server) }
        def build
          ::MCP::Server.new(name: "fleet-notion", version: Fleet::VERSION, tools: tools)
        end

        sig { returns(T::Array[T.class_of(::MCP::Tool)]) }
        def tools
          [search_tool, page_tool, create_writeup_tool, append_section_tool]
        end

        # ---- tool handlers (public so specs can call them directly) ---------------------

        sig { params(query: String, limit: Integer, client: T.nilable(Client)).returns(T::Hash[String, T.untyped]) }
        def search(query:, limit: 10, client: nil)
          { "results" => client!(client).search(query, database_ids: @databases.values, limit: limit) }
        end

        sig { params(page_id: String, client: T.nilable(Client)).returns(T::Hash[String, T.untyped]) }
        def fetch_page(page_id:, client: nil)
          client!(client).get_page(page_id)
        end

        sig do
          params(template: String, fields: T::Hash[String, T.untyped], client: T.nilable(Client),
                 platform: T.nilable(T::Hash[String, String])).returns(T::Hash[String, T.untyped])
        end
        def create_writeup(template:, fields:, client: nil, platform: nil)
          tpl = @templates[template] or raise Template::ValidationError, "unknown template '#{template}'"
          database_id = @databases[template] or raise Template::ValidationError,
                                                      "no database configured for '#{template}'"
          # JSON-RPC arguments arrive with symbol keys at every level; templates read strings.
          rendered = tpl.render(JSON.parse(JSON.generate(fields)), platform: platform || @platform)
          page = client!(client).create_page(database_id: database_id, properties: rendered.fetch("properties"),
                                             children: rendered.fetch("children"))
          { "url" => page["url"], "id" => page["id"], "title" => rendered.fetch("title") }
        end

        sig do
          params(page_id: String, template: String, section: String, content: T.untyped, client: T.nilable(Client))
            .returns(T::Hash[String, T.untyped])
        end
        def append_section(page_id:, template:, section:, content:, client: nil)
          tpl = @templates[template] or raise Template::ValidationError, "unknown template '#{template}'"
          blocks = tpl.section_blocks_for(section, content)
          { "appended_blocks" => client!(client).append_children(page_id, blocks) }
        end

        # The client, platform properties and RunContext one call runs with: the run's, after
        # the call is checked against the run's plan, behind the mount; the configured ones (and
        # no context) otherwise.
        sig do
          params(server_context: T.untyped, tool: String, args: T::Hash[Symbol, T.untyped])
            .returns([Client, T::Hash[String, String], T.nilable(RunContext)])
        end
        def run_scope(server_context, tool, args)
          context = RunContext.from(server_context)
          return [client!(nil), @platform, nil] if context.nil?

          context.check!(tool, args)
          [Client.new(token: context.lease(tool, args).value(TOKEN_VAR), api: @api),
           @platform.merge("run_id" => context.run_id), context]
        end

        # A write's effect at most once per approval (RunContext#once): a retry of the same
        # attempt gets the first attempt's answer. Without a context the write just runs.
        sig do
          params(context: T.nilable(RunContext), tool: String, args: T::Hash[Symbol, T.untyped],
                 block: T.proc.returns(T::Hash[String, T.untyped])).returns(T::Hash[String, T.untyped])
        end
        def once(context, tool, args, &block)
          return block.call if context.nil?

          JSON.parse(context.once(tool, args) { JSON.generate(block.call) })
        end

        private

        sig { params(client: T.nilable(Client)).returns(Client) }
        def client!(client)
          client || @client || raise(RunContext::Refused, "notion serves runs only, through the platform mount")
        end

        sig { params(result: T::Hash[String, T.untyped]).returns(::MCP::Tool::Response) }
        def ok(result)
          ::MCP::Tool::Response.new([{ type: "text", text: JSON.pretty_generate(result) }])
        end

        sig { params(error: StandardError).returns(::MCP::Tool::Response) }
        def fail_response(error)
          ::MCP::Tool::Response.new([{ type: "text", text: "error: #{error.message}" }], error: true)
        end

        sig { params(block: T.proc.returns(T::Hash[String, T.untyped])).returns(::MCP::Tool::Response) }
        def guarded(&block)
          ok(block.call)
        rescue Template::ValidationError, Client::Error, RunContext::Refused, Lease::Error => e
          fail_response(e)
        end

        sig { returns(T.class_of(::MCP::Tool)) }
        def search_tool
          server = self
          schema = { properties: { query: { type: "string" }, limit: { type: "integer" } }, required: ["query"] }
          ::MCP::Tool.define(name: "search", description: "Search write-ups and pages the agent may read",
                             input_schema: schema) do |query:, limit: 10, server_context: nil, **_extra|
            server.send(:guarded) do
              client, = server.run_scope(server_context, "search", { query: query, limit: limit })
              server.search(query: query, limit: limit, client: client)
            end
          end
        end

        sig { returns(T.class_of(::MCP::Tool)) }
        def page_tool
          server = self
          ::MCP::Tool.define(name: "get_page", description: "Fetch a page's title and text",
                             input_schema: { properties: { page_id: { type: "string" } },
                                             required: ["page_id"] }) do |page_id:, server_context: nil, **_extra|
            server.send(:guarded) do
              client, = server.run_scope(server_context, "get_page", { page_id: page_id })
              server.fetch_page(page_id: page_id, client: client)
            end
          end
        end

        sig { returns(T.class_of(::MCP::Tool)) }
        def create_writeup_tool
          server = self
          names = @templates.keys
          descriptions = @templates.map { |n, t| "#{n}: #{t.description}" }.join("; ")
          one_of = @templates.values.map(&:input_schema)
          ::MCP::Tool.define(
            name: "create_writeup",
            description: "File a write-up from a platform template. Templates: #{descriptions}. " \
                         "Supply `template` and `fields` matching that template's schema.",
            input_schema: { properties: { template: { type: "string", enum: names },
                                          fields: { type: "object", oneOf: one_of } }, required: %w[template fields] }
          ) do |server_context: nil, **args|
            server.send(:guarded) do
              client, platform, context = server.run_scope(server_context, "create_writeup", args)
              server.once(context, "create_writeup", args) do
                server.create_writeup(template: args.fetch(:template), fields: args.fetch(:fields), client: client,
                                      platform: platform)
              end
            end
          end
        end

        sig { returns(T.class_of(::MCP::Tool)) }
        def append_section_tool
          server = self
          ::MCP::Tool.define(
            name: "append_section",
            description: "Append a template section (text or bullet list) to an existing write-up page",
            input_schema: { properties: { page_id: { type: "string" }, template: { type: "string" },
                                          section: { type: "string" },
                                          content: { oneOf: [{ type: "string" },
                                                             { type: "array", items: { type: "string" } }] } },
                            required: %w[page_id template section content] }
          ) do |server_context: nil, **args|
            server.send(:guarded) do
              client, _, context = server.run_scope(server_context, "append_section", args)
              server.once(context, "append_section", args) do
                server.append_section(page_id: args.fetch(:page_id), template: args.fetch(:template),
                                      section: args.fetch(:section), content: args.fetch(:content), client: client)
              end
            end
          end
        end
      end

      class << self
        extend T::Sig

        # Builds the server from the environment: NOTION_DATABASES (JSON {template =>
        # database id}), NOTION_TEMPLATES_DIR, NOTION_API_URL, FLEET_RUN_ID / FLEET_RUN_URL,
        # and NOTION_TOKEN. The stdio server needs the token (`token_required`); the mount
        # leases each run's own and needs NOTION_DATABASES instead.
        sig do
          params(env: T::Hash[String, T.nilable(String)], templates_dir: String, token_required: T::Boolean)
            .returns(Server)
        end
        def from_env(env, templates_dir: File.expand_path("../../../../templates/notion", __dir__),
                     token_required: true)
          token = env["NOTION_TOKEN"].to_s
          raise ArgumentError, "NOTION_TOKEN is required" if token_required && token.empty?
          raise ArgumentError, "NOTION_DATABASES is required" if !token_required && env["NOTION_DATABASES"].nil?

          databases = JSON.parse(env["NOTION_DATABASES"] || "{}")
          platform = { "run_id" => env["FLEET_RUN_ID"], "run_url" => env["FLEET_RUN_URL"] }.compact
          templates = Template.load_dir(env["NOTION_TEMPLATES_DIR"] || templates_dir)
          api = env["NOTION_API_URL"] || Client::API
          client = token.empty? ? nil : Client.new(token: token, api: api)
          Server.new(client: client, templates: templates, databases: databases, platform: platform, api: api)
        end
      end
    end
  end
end

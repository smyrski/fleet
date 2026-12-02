# typed: strict
# frozen_string_literal: true

require "yaml"
require "sorbet-runtime"
require "mcp"
require "fleet/version"
require "fleet/mcp/run_context"
require "fleet/mcp/service_credentials"
require "fleet/mcp/pagerduty/client"
require "fleet/mcp/pagerduty/scope"
require "fleet/mcp/pagerduty/reads"
require "fleet/mcp/pagerduty/writes"

module Fleet
  module MCP
    module Pagerduty
      # Builds the `pagerduty` MCP server. Its tools, names, descriptions and input schemas
      # come from the catalog entry (lib/fleet/controller/catalog/pagerduty.yaml), so what
      # the model sees and what the server accepts cannot drift.
      #
      # Every call: the run's RunContext (only behind the mount; there is no stdio server),
      # `check!` against the run's plan (allowed tool, pins, enum constraints), for `resolve`
      # and `create_incident` this call's approval token consumed whatever the credential
      # (they always need a person), the bound credential leased with the run's tool token
      # (the read binding for reads, the write binding for writes), the call's scope from the
      # agent's pins, then the operation. A write runs inside RunContext#once. Output is
      # capped at `max_bytes`.
      class Server
        extend T::Sig

        CATALOG = T.let(File.expand_path("../../controller/catalog/pagerduty.yaml", __dir__), String)
        TOKEN_VAR = "PAGERDUTY_TOKEN"
        DEFAULT_MAX_BYTES = 16_384
        READS = %w[incidents incident oncall services change_events].freeze
        WRITES = %w[add_note acknowledge reassign escalate resolve create_incident].freeze
        # Always need this call's approval, even with an ungated write credential or an agent
        # that excepted them (the catalog makes them destructive, which no agent can except).
        ALWAYS_APPROVED = %w[resolve create_incident].freeze

        sig { params(api: String, max_bytes: Integer).void }
        def initialize(api:, max_bytes: DEFAULT_MAX_BYTES)
          @api = api
          @max_bytes = max_bytes
        end

        sig { returns(::MCP::Server) }
        def build
          ::MCP::Server.new(name: "pagerduty", version: Fleet::VERSION, tools: tools)
        end

        sig { returns(T::Array[T.class_of(::MCP::Tool)]) }
        def tools
          server = self
          catalog_tools.map do |name, entry|
            schema = T.cast(entry.fetch("input_schema"), T::Hash[String, T.untyped]).except("additionalProperties")
            ::MCP::Tool.define(name: name, description: entry["description"].to_s.strip,
                               input_schema: schema) do |server_context: nil, **args|
              server.respond { server.call(server_context, name, args) }
            end
          end
        end

        # One call, from the mount's RunContext to the capped text answer.
        sig { params(server_context: T.untyped, tool: String, args: T::Hash[Symbol, T.untyped]).returns(String) }
        def call(server_context, tool, args)
          context = RunContext.require!(server_context)
          context.check!(tool, args)
          context.consume_approval!(tool, args) if ALWAYS_APPROVED.include?(tool)
          lease = context.lease(tool, args)
          scope = Scope.from(context)
          if READS.include?(tool)
            return cap(read(Reads.new(client: client(lease, write: false), scope: scope), tool, args))
          end

          writes = Writes.new(client: client(lease, write: true), scope: scope, run_id: context.run_id,
                              call_id: context.call_id)
          context.once(tool, args) { cap(write(writes, tool, args)) }
        end

        sig { params(block: T.proc.returns(String)).returns(::MCP::Tool::Response) }
        def respond(&block)
          ::MCP::Tool::Response.new([{ type: "text", text: block.call }])
        rescue Operations::Error, Client::Error, RunContext::Refused, Lease::Error => e
          ::MCP::Tool::Response.new([{ type: "text", text: e.message }], error: true)
        end

        sig { params(text: String).returns(String) }
        def cap(text)
          return text if text.bytesize <= @max_bytes

          notice = "\n[truncated: #{text.bytesize} bytes total; narrow the filters or lower the limit]"
          T.must(text.byteslice(0, [@max_bytes - notice.bytesize, 0].max)).scrub("") + notice
        end

        private

        sig { returns(T::Hash[String, T::Hash[String, T.untyped]]) }
        def catalog_tools
          T.cast(YAML.safe_load_file(CATALOG, aliases: false).fetch("spec").fetch("tools"),
                 T::Hash[String, T::Hash[String, T.untyped]])
        end

        # The token is the kv secret's `token` key (or its only key); a write also needs its
        # `from` key, the email of the PagerDuty user writes are attributed to.
        sig { params(lease: Lease, write: T::Boolean).returns(Client) }
        def client(lease, write:)
          token = lease.fields["token"] || lease.value(TOKEN_VAR)
          from = lease.fields["from"]
          if write && (from.nil? || from.empty?)
            raise Lease::Error, "pagerduty writes need the PagerDuty user's email: add a `from` key to the kv secret " \
                                "of credential #{lease.name}"
          end
          Client.new(token: token, api: @api, from: write ? from : nil)
        end

        sig { params(reads: Reads, tool: String, args: T::Hash[Symbol, T.untyped]).returns(String) }
        def read(reads, tool, args)
          case tool
          when "incidents"
            reads.incidents(service_id: args[:service_id], statuses: args[:statuses], urgency: args[:urgency],
                            since: args[:since], until_time: args[:until], limit: args[:limit], offset: args[:offset])
          when "incident" then reads.incident(incident_id: args[:incident_id])
          when "oncall"
            reads.oncall(service_id: args[:service_id], escalation_policy_id: args[:escalation_policy_id])
          when "services" then reads.services(query: args[:query], limit: args[:limit])
          else reads.change_events(service_id: args[:service_id], since: args[:since], until_time: args[:until],
                                   limit: args[:limit])
          end
        end

        sig { params(writes: Writes, tool: String, args: T::Hash[Symbol, T.untyped]).returns(String) }
        def write(writes, tool, args)
          case tool
          when "add_note" then writes.add_note(incident_id: args[:incident_id], content: args[:content])
          when "acknowledge" then writes.acknowledge(incident_id: args[:incident_id])
          when "resolve" then writes.resolve(incident_id: args[:incident_id], resolution: args[:resolution])
          when "reassign"
            writes.reassign(incident_id: args[:incident_id], user_ids: args[:user_ids],
                            escalation_policy_id: args[:escalation_policy_id])
          when "escalate" then writes.escalate(incident_id: args[:incident_id],
                                               escalation_level: args[:escalation_level])
          else
            writes.create_incident(service_id: args[:service_id], title: args[:title], urgency: args[:urgency],
                                   details: args[:details], escalation_policy_id: args[:escalation_policy_id])
          end
        end
      end
    end
  end
end

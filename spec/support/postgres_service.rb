# typed: false
# frozen_string_literal: true

require "fleet"
require "fleet/mcp/postgres"
require "support/factories"
require "support/fake_pg"

# The postgres tool service's specs: a run whose plan has every postgres tool (the catalog's
# schemas, with `pins` applied as the resolver would), a read credential `db-ro` and an
# approval-gated (`gated`) write credential `db-rw`, both for `target`, leased by a double;
# the server connects through `database`, which records its params in `connected` and hands
# back `conn`, a FakePg connection answering `routes`.
RSpec.shared_context "with the postgres service" do
  include FakePg

  let(:target) { "postgres://db.internal:6432/payments?sslmode=require" }
  let(:pins) { { "target" => "db.internal:6432/payments" } }
  let(:gated) { true }
  let(:routes) { [] }
  let(:conn) { fake_pg(routes) }
  let(:settings) { Fleet::MCP::Postgres::Database::Settings.new(hosts: ["db.internal:6432"], max_bytes: 4096) }

  define_method(:connected) { @connected ||= [] }
  define_method(:leased) { @leased ||= [] }
  define_method(:store) { @store ||= Fleet::Registry::MemoryStore.new }
  define_method(:server) { @server ||= Fleet::MCP::Postgres::Server.new(database: database) }
  define_method(:scalar_pins) { pins.reject { |_, v| v.is_a?(Array) } }

  define_method(:database) do
    @database ||= Fleet::MCP::Postgres::Database.new(settings: settings, connect: lambda { |params|
      connected << params
      conn
    })
  end

  define_method(:credentials) do
    @credentials ||= instance_double(Fleet::MCP::ServiceCredentials).tap do |double|
      allow(double).to receive(:lease) do |_run, spec|
        leased << spec.name
        Fleet::MCP::Lease.new(name: spec.name, engine: "database",
                              fields: { "username" => "v-#{spec.name}", "password" => "pw-#{spec.name}",
                                        "url" => "postgresql://redacted" })
      end
    end
  end

  # The catalog's tools, with `pins` applied as the resolver applies constraints.
  define_method(:tools) do
    risks = { "cancel_backend" => "write", "terminate_backend" => "destructive", "execute" => "destructive" }
    @tools ||= Fleet::MCP::Postgres::Server.catalog_tools.map do |name, (_description, schema)|
      input = Marshal.load(Marshal.dump(schema))
      pins.each do |param, value|
        next unless value.is_a?(Array)

        (input["properties"] ||= {})[param] = (input.dig("properties", param) || {}).merge("enum" => value)
      end
      risk = risks.fetch(name, "read")
      Factories.tool_schema(name: "postgres__#{name}", server: "postgres", risk: risk, input_schema: input,
                            requires_approval: risk != "read", pinned_arguments: scalar_pins)
    end
  end

  define_method(:plan) do
    c = Fleet::Contracts
    @plan ||= Factories.run_plan(
      tools: tools,
      credentials: [c::CredentialSpec.new(name: "db-ro", engine: "database", role: "ro", target: target),
                    c::CredentialSpec.new(name: "db-rw", engine: "database", role: "rw", target: target,
                                          require_approval: gated)],
      mcp_servers: [c::McpServerSpec.new(name: "postgres", transport: "streamable", service: true,
                                         credentials: ["db-ro"], write_credentials: ["db-rw"])]
    )
  end

  define_method(:context) do |call_id: "toolu_1", token: nil, key: "run_1:1:toolu_1", run_plan: plan|
    Fleet::MCP::RunContext.new(
      run_id: "run_1", server: "postgres", plan: run_plan, store: store, credentials: credentials,
      call: Fleet::MCP::RunContext::CallInfo.new(id: call_id, approval_token: token, idempotency_key: key),
      clock: -> { Time.utc(2026, 11, 13, 12) }
    )
  end

  # An approval token for this call, as control issues it when a person approves.
  define_method(:approve) do |tool, args, call_id: "toolu_1"|
    token, digest = Fleet::Registry::ApprovalTokens.mint
    store.approval_tokens.issue(Fleet::Registry::ApprovalTokenRecord.new(
                                  digest: digest, approval_id: "run_1:1:#{call_id}:#{tool}", run_id: "run_1",
                                  call_id: call_id, tool: tool, issued_at: "2026-11-13T11:00:00Z",
                                  expires_at: "2026-11-13T13:00:00Z",
                                  args_digest: Fleet::Registry::ApprovalTokens.args_digest(args, scalar_pins.keys)
                                ))
    token
  end

  # One tools/call as the mount makes it, pinned arguments injected: [error?, text].
  define_method(:call) do |tool, ctx = context, **args|
    injected = scalar_pins.transform_keys(&:to_sym).merge(args)
    response = server.respond(tool, Struct.new(:auth_info).new(ctx), injected)
    [response.error?, response.content.first[:text]]
  end

  # A Scope for a direct call on Reads, Monitor or Writes.
  define_method(:scope_for) do |tool, ctx = context, **args|
    Fleet::MCP::Postgres::Scope.new(context: ctx, tool: tool, args: scalar_pins.merge(args.transform_keys(&:to_s)))
  end
end

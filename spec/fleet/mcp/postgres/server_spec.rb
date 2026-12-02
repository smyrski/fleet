# typed: false
# frozen_string_literal: true

require "support/postgres_service"
require "fleet/mcp/mounts"

RSpec.describe Fleet::MCP::Postgres::Server do
  include_context "with the postgres service"

  it "offers the catalog entry's tools with its descriptions and schemas" do
    built = server.build
    expect(built.tools.keys).to eq(%w[query explain tables describe_table activity locks slow_queries replication
                                      cancel_backend terminate_backend execute])
    query = built.tools.fetch("query")
    expect(query.description).to include("READ ONLY transaction that is always rolled back")
    expect(query.input_schema_value.to_h).to include(required: ["sql"])
    expect(query.input_schema_value.to_h).not_to have_key(:additionalProperties)
  end

  it "answers calls through the built tools" do
    tool = server.build.tools.fetch("tables")
    response = tool.call(server_context: Struct.new(:auth_info).new(context(run_plan: Factories.run_plan(tools: []))))
    expect([response.error?, response.content.first[:text]]).to eq([true, "run run_1 may not call postgres.tables"])
  end

  it "builds from the environment, and needs the allowed hosts" do
    built = described_class.from_env("FLEET_PG_HOSTS" => " db.internal:6432, ,*.rds.example ",
                                     "FLEET_PG_MAX_BYTES" => "1000", "FLEET_PG_CONNECT_TIMEOUT_SECONDS" => "3",
                                     "FLEET_PG_STATEMENT_TIMEOUT_MS" => "9000", "FLEET_PG_LOCK_TIMEOUT_MS" => "100",
                                     "FLEET_PG_IDLE_TIMEOUT_MS" => "200")
    expect(built.database.settings.serialize)
      .to eq("hosts" => ["db.internal:6432", "*.rds.example"], "max_bytes" => 1000, "connect_timeout_s" => 3,
             "statement_timeout_ms" => 9000, "lock_timeout_ms" => 100, "idle_timeout_ms" => 200)
    expect(described_class.from_env("FLEET_PG_HOSTS" => "db").database.settings.statement_timeout_ms).to eq(30_000)
    expect { described_class.from_env({}) }
      .to raise_error(Fleet::MCP::Postgres::Error, /FLEET_PG_HOSTS is required/)
  end

  it "is mounted when its hosts are configured" do
    Fleet::MCP::Mounts.env = { "FLEET_PG_HOSTS" => "db.internal" }
    Fleet::MCP::Mounts.logger = Logger.new(StringIO.new)
    expect(Fleet::MCP::Mounts.configured.keys).to eq(["postgres"])
  ensure
    Fleet::MCP::Mounts.env = nil
    Fleet::MCP::Mounts.logger = nil
  end

  it "serves runs only, and only the tools and pins of the run's plan" do
    response = server.respond("tables", nil, {})
    expect([response.error?, response.content.first[:text]])
      .to eq([true, "this tool serves runs only, through the platform mount"])
    narrow = Factories.run_plan(tools: [], mcp_servers: plan.mcp_servers, credentials: plan.credentials)
    expect(call("tables", context(run_plan: narrow))).to eq([true, "run run_1 may not call postgres.tables"])
    expect(call("tables", target: "postgres://elsewhere:5432/other"))
      .to eq([true, 'postgres.tables: target is pinned to "db.internal:6432/payments" for this agent'])
    expect(connected).to be_empty
  end

  it "answers bad arguments as tool errors" do
    expect(call("cancel_backend", context(token: "t"), pid: "not a pid", backend_start: "x", query_start: "y").first)
      .to be(true)
  end

  context "with a large answer" do
    let(:routes) do
      [[/\AFETCH/, { fields: ["n"], values: Array.new(1000) { |i| ["value #{i}"] } }], [/\AMOVE/, { cmd_tuples: 0 }]]
    end

    it "caps it at the platform's byte limit" do
      text = call("query", sql: "select n from big", max_rows: 1000).last
      expect(text.bytesize).to be <= 4096
      expect(text).to end_with("narrow the query or lower max_rows]")
    end
  end
end

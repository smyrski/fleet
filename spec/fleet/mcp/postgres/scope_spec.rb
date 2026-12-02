# typed: false
# frozen_string_literal: true

require "support/postgres_service"

RSpec.describe Fleet::MCP::Postgres::Scope do
  include_context "with the postgres service"

  let(:refused) { Fleet::MCP::RunContext::Refused }

  it "normalises targets to host:port/db" do
    expect(described_class.key("postgres://db.internal:6432/payments?sslmode=require"))
      .to eq("db.internal:6432/payments")
    expect(described_class.key("db.internal/payments")).to eq("db.internal:5432/payments")
    expect(described_class.key("postgres://bad host/x")).to eq("postgres://bad host/x")
  end

  it "leases the bound credential and holds its target to the pin and the call" do
    scope = scope_for("query", sql: "select 1")
    scope.check!
    credential = scope.credential
    expect([credential.lease.name, credential.target]).to eq(["db-ro", target])
    expect(scope.application_name).to eq("fleet/run_1/query")

    other = scope_for("query", sql: "select 1", target: "postgres://elsewhere:5432/payments")
    expect { other.credential }
      .to raise_error(refused, "postgres.query: credential db-ro is for target db.internal:6432/payments, not " \
                               "elsewhere:5432/payments")
  end

  context "when the agent's targets are a list" do
    let(:pins) { { "target" => ["other.internal:5432/payments"] } }

    it "refuses a credential whose target is not on it" do
      expect { scope_for("tables").credential }
        .to raise_error(refused, "postgres.tables: credential db-ro's target db.internal:6432/payments is outside " \
                                 "this agent's targets (other.internal:5432/payments)")
    end
  end

  context "without pins" do
    let(:pins) { {} }

    it "takes any schema and the credential's target, and refuses a credential without one" do
      scope = scope_for("query", sql: "select 1", schema: "audit")
      expect(scope.schemas).to be_nil
      expect(scope.search_path).to eq(["audit"])
      expect(scope_for("query", sql: "select 1").search_path).to be_nil
      expect(scope.credential.target).to eq(target)

      bare = plan.credentials.map { |c| Fleet::Contracts::CredentialSpec.new(**c.serialize.transform_keys(&:to_sym), target: nil) }
      ctx = context(run_plan: Factories.run_plan(tools: tools, credentials: bare, mcp_servers: plan.mcp_servers))
      expect { scope_for("query", ctx, sql: "select 1").credential }
        .to raise_error(Fleet::MCP::Lease::Error, "database credential db-ro needs a target")
    end
  end

  context "with schemas pinned" do
    let(:pins) { { "schema" => %w[payments audit] } }

    it "confines schemas to the list and uses it as the search_path" do
      scope = scope_for("tables")
      expect(scope.schemas).to eq(%w[payments audit])
      expect(scope.search_path).to eq(%w[payments audit])
      expect(scope.schema!("audit")).to eq("audit")
      expect { scope.schema!("public") }
        .to raise_error(refused, "postgres.tables: schema public is outside this agent's schemas (payments, audit)")
    end
  end

  it "runs a write at most once through the run context" do
    token = approve("cancel_backend", { "pid" => 1 })
    runs = 0
    2.times do
      scope = scope_for("cancel_backend", context(token: token), pid: 1)
      expect(scope.write { "done #{runs += 1}" }).to eq("done 1")
    end
  end
end

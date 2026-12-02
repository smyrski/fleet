# typed: false
# frozen_string_literal: true

require "support/postgres_service"

RSpec.describe Fleet::MCP::Postgres::Database do
  include_context "with the postgres service"

  it "connects as the leased user to the target, with every timeout and the run's application_name" do
    expect(database.read(scope_for("query", sql: "select 1")) { |_conn| "ok" }).to eq("ok")
    expect(connected).to eq([{ sslmode: "require", host: "db.internal", port: 6432, dbname: "payments",
                               user: "v-db-ro", password: "pw-db-ro", connect_timeout: 10,
                               application_name: "fleet/run_1/query",
                               options: "-c statement_timeout=30000 -c lock_timeout=5000 " \
                                        "-c idle_in_transaction_session_timeout=60000 -c TimeZone=UTC" }])
    expect(pg_sql).to eq(["BEGIN READ ONLY", "SET LOCAL statement_timeout = 30000", "ROLLBACK"])
    expect(conn).to have_received(:close)
  end

  context "with a target that sets its own options and no port" do
    let(:target) { "postgres://db.internal/payments?options=-c%20work_mem%3D64MB&user=ignored&application_name=x" }
    let(:pins) { { "schema" => "payments" } }
    let(:gated) { false }
    let(:settings) { described_class::Settings.new(hosts: ["*.internal"]) }

    it "keeps the target's options before its own and uses the default port" do
      database.write(scope_for("execute", sql: "delete from t", timeout_seconds: 500)) { |_conn| "ok" }
      expect(connected.first).to include(port: 5432, user: "v-db-rw",
                                         options: start_with("-c work_mem=64MB -c statement_timeout=30000"))
      expect(connected.first).not_to include(application_name: "x")
      expect(pg_sql).to eq(["BEGIN", "SET LOCAL statement_timeout = 120000", 'SET LOCAL search_path = "payments"',
                            "COMMIT"])
    end
  end

  it "refuses a host the platform does not allow, before connecting" do
    restricted = described_class.new(settings: described_class::Settings.new(hosts: ["db.internal:5432", "other"]),
                                     connect: ->(_params) { raise "never" })
    expect { restricted.session(scope_for("tables")) { |_conn| "x" } }
      .to raise_error(Fleet::MCP::RunContext::Refused,
                      "postgres.tables: target host db.internal:6432 is not one the platform allows (FLEET_PG_HOSTS)")
  end

  it "matches hosts exactly, by subdomain wildcard, and by port" do
    settings = described_class::Settings.new(hosts: ["DB.internal", "*.rds.example:5432"])
    expect(settings.host_allowed?("db.INTERNAL", 1)).to be(true)
    expect(settings.host_allowed?("a.b.rds.example", 5432)).to be(true)
    expect(settings.host_allowed?("a.rds.example", 6432)).to be(false)
    expect(settings.host_allowed?("rds.example", 5432)).to be(false)
  end

  it "takes a call's timeout within bounds" do
    expect(database.timeout_ms(scope_for("query", timeout_seconds: 0))).to eq(1000)
    expect(database.timeout_ms(scope_for("query", timeout_seconds: 45))).to eq(45_000)
    expect(database.timeout_ms(scope_for("query"))).to eq(30_000)
  end

  it "closes the session when the block fails" do
    expect { database.read(scope_for("query")) { |_conn| raise ArgumentError, "boom" } }.to raise_error(ArgumentError)
    expect(conn).to have_received(:close)
    expect(pg_sql).not_to include("ROLLBACK")
  end

  it "connects with PG by default" do
    allow(PG).to receive(:connect).and_return(conn)
    plain = described_class.new(settings: settings)
    plain.session(scope_for("tables")) { |_conn| nil }
    expect(PG).to have_received(:connect).with(hash_including(user: "v-db-ro", host: "db.internal"))
  end

  it "words Postgres errors for the model" do
    scope = scope_for("query")
    expect(described_class.message(scope, pg_error(PG::DivisionByZero, "division by zero", "22012")))
      .to eq("postgres.query: division by zero (SQLSTATE 22012)")
    multiple = pg_error(PG::SyntaxError, "cannot insert multiple commands into a prepared statement", "42601")
    expect(described_class.message(scope, multiple))
      .to eq("postgres.query: one statement per call; multiple statements are refused")
    expect(described_class.message(scope, PG::ConnectionBad.new("ERROR:  could not connect\nDETAIL: x")))
      .to eq("postgres.query: could not connect")
  end
end

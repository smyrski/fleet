# typed: false
# frozen_string_literal: true

require "fleet/control/database_driver"

RSpec.describe Fleet::Control::DatabaseDriver::Postgres do
  let(:conn) { instance_double(PG::Connection, exec: nil, close: nil) }
  let(:result) { instance_double(PG::Result, to_a: [{ "id" => "1", "failed_at" => "2026-11-01 10:00:00+00" }]) }
  let(:seen) { {} }
  let(:driver) do
    described_class.new(connect: lambda do |params|
      seen[:params] = params
      conn
    end)
  end
  let(:query) do
    Fleet::Control::DatabaseDriver::Query.new(
      target: "postgres://replica.internal:6432/payments?sslmode=require", username: "v-ro", password: "pw",
      sql: "SELECT id, failed_at FROM r WHERE failed_at > :cursor AND x::cursor IS NULL -- recent\n;",
      cursor: "2026-11-01T00:00:00Z", column: "failed_at", limit: 500, timeout_ms: 30_000
    )
  end

  it "runs the wrapped query read-only with a statement timeout and the cursor bound" do
    allow(conn).to receive(:exec_params).and_return(result)
    expect(driver.rows(query)).to eq([{ "id" => "1", "failed_at" => "2026-11-01 10:00:00+00" }])
    expect(seen[:params]).to eq(host: "replica.internal", port: 6432, dbname: "payments", user: "v-ro",
                                password: "pw", sslmode: "require", connect_timeout: 10,
                                application_name: "fleet-poller")
    expect(conn).to have_received(:exec).with("BEGIN READ ONLY").ordered
    expect(conn).to have_received(:exec).with("SET LOCAL statement_timeout = 30000").ordered
    expect(conn).to have_received(:exec_params).with(
      "SELECT * FROM (SELECT id, failed_at FROM r WHERE failed_at > $1 AND x::cursor IS NULL -- recent\n) " \
      "AS fleet_poll ORDER BY \"failed_at\" LIMIT 500", ["2026-11-01T00:00:00Z"]
    )
    expect(conn).to have_received(:close)
  end

  it "defaults the port, closes on failure, and hides the server message" do
    allow(conn).to receive(:exec_params).and_raise(PG::QueryCanceled, "canceling statement: row 42 secret")
    plain = Fleet::Control::DatabaseDriver::Query.new(**query.serialize.transform_keys(&:to_sym),
                                                      target: "postgres://db/payments")
    expect { driver.rows(plain) }
      .to raise_error(Fleet::Control::DatabaseDriver::Error, "postgres query failed: PG::QueryCanceled")
    expect(seen[:params]).to include(host: "db", port: 5432, dbname: "payments")
    expect(conn).to have_received(:close)
  end

  it "connects with PG by default and never prints the password" do
    allow(PG).to receive(:connect).and_return(conn)
    allow(conn).to receive(:exec_params).and_return(result)
    described_class.new.rows(query)
    expect(PG).to have_received(:connect).with(hash_including(user: "v-ro"))
    expect(query.inspect).to include("v-ro", "[REDACTED]")
    expect(query.to_s).not_to include("pw")
  end
end

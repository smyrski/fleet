# typed: false
# frozen_string_literal: true

# rubocop:disable RSpec/ExampleLength -- one example seeds old rows, migrates, and checks every table

require "rails_helper"
require "support/factories"
require Rails.root.join("db/migrate/20261102000200_money_to_integer_micros").to_s

# The data conversion of the money migration, run down and up again on the test database
# inside the example's transaction (SQLite DDL is transactional, so nothing leaks).
RSpec.describe MoneyToIntegerMicros do
  let(:connection) { ActiveRecord::Base.lease_connection }
  let(:migration) { described_class.new }

  define_method(:migrate) do |direction|
    ActiveRecord::Migration.suppress_messages { migration.migrate(direction) }
  end

  define_method(:rows) do |sql|
    connection.select_rows(sql)
  end

  define_method(:column_type) do |table, column|
    connection.columns(table).find { |c| c.name == column }&.sql_type&.downcase
  end

  after { [Registry::Cost, Registry::Run, Registry::QuotaEntry, Registry::AgentVersion].each(&:reset_column_information) }

  describe ".to_micros" do
    it "reads each stored double through its decimal text and rounds half up once" do
      expect(described_class.to_micros(0.0014)).to eq(1_400)
      expect(described_class.to_micros(1.005)).to eq(1_005_000) # 1.005 * 1e6 is 1_004_999.99... as a Float
      expect(described_class.to_micros(0.1 + 0.2)).to eq(300_000) # a drifted Float sum lands on its micro
      expect(described_class.to_micros(1.0e-05)).to eq(10)
      expect(described_class.to_micros(0.0000005)).to eq(1) # exactly half a micro rounds up
      expect(described_class.to_micros(0.00000049)).to eq(0)
      expect(described_class.to_micros(0.0000015)).to eq(2)
      expect(described_class.to_micros(-0.0000005)).to eq(-1) # half away from zero
      expect(described_class.to_micros(5)).to be_an(Integer).and eq(5_000_000)
      expect(described_class.to_micros(1.0e+16)).to eq(10_000_000_000_000_000_000_000)
    end

    it "turns micros back into the nearest double for down" do
      expect(described_class.to_usd(1_400)).to eq(0.0014)
      expect(described_class.to_usd(1_005_000)).to eq(1.005)
    end
  end

  it "converts the float columns and the JSON money fields to bigint micros, and back" do
    migrate(:down)
    expect(column_type("costs", "cost_usd")).to eq("float")
    plan = Factories.run_plan.to_h
    plan["budget"] = plan["budget"].except("max_usd_micros").merge("max_usd" => 1.005)
    plan["quotas"] = { "daily_usd" => 0.1 + 0.2, "monthly_usd" => 300 }
    bare = plan.merge("quotas" => {}) # no quotas, nothing to rename there
    [["v1", plan], ["v2", bare]].each_with_index do |(hash, p), i|
      connection.execute(<<~SQL.squish)
        INSERT INTO agent_versions (id, team, name, bundle_hash, bundle_uri, plan, active, created_at, triggers)
        VALUES (#{i + 1}, 't', 'a', '#{hash}', 'u', #{connection.quote(JSON.generate(p))}, 1, 'x', '[]')
      SQL
    end
    connection.execute(<<~SQL.squish)
      INSERT INTO runs (run_id, team, name, bundle_hash, trigger_id, root_run_id, lineage, status, started_at,
                        outcome, spend_usd)
      VALUES ('r1', 't', 'a', 'v1', 'e1', 'r1', '{}', 'succeeded', 'x',
              #{connection.quote(JSON.generate('status' => 'succeeded', 'spend_usd' => 0.1 + 0.2))}, #{0.1 + 0.2}),
             ('r2', 't', 'a', 'v1', 'e2', 'r2', '{}', 'running', 'x', NULL, 0.0)
    SQL
    [[1, 0.0014], [2, 0.0014], [3, 1.0e-05], [4, 0.0000005]].each do |turn, usd|
      connection.execute(<<~SQL.squish)
        INSERT INTO costs (run_id, turn, model, team, name, root_run_id, provider, usage, cost_usd, created_at)
        VALUES ('r1', #{turn}, 'm', 't', 'a', 'r1', 'p', '{}', #{usd}, 'x')
      SQL
    end
    connection.execute("INSERT INTO quota_entries (run_id, team, name, amount_usd, settled, created_at) " \
                       "VALUES ('r1', 't', 'a', 5.0, 1, 'x')")

    migrate(:up)

    expect(%w[cost_usd_micros spend_usd_micros amount_usd_micros].zip(%w[costs runs quota_entries])
             .map { |column, table| column_type(table, column) }).to eq(%w[bigint bigint bigint])
    expect(column_type("costs", "cost_usd")).to be_nil
    expect(rows("SELECT turn, cost_usd_micros FROM costs ORDER BY turn")).to eq([[1, 1_400], [2, 1_400], [3, 10],
                                                                                 [4, 1]])
    expect(rows("SELECT run_id, spend_usd_micros FROM runs ORDER BY run_id")).to eq([["r1", 300_000], ["r2", 0]])
    expect(rows("SELECT amount_usd_micros FROM quota_entries")).to eq([[5_000_000]])
    stored = rows("SELECT plan FROM agent_versions ORDER BY id").map { |(text)| JSON.parse(text) }
    expect(stored[0]["budget"]).to include("max_usd_micros" => 1_005_000)
    expect(stored[0]["budget"]).not_to have_key("max_usd")
    expect(stored[0]["quotas"]).to eq("daily_usd_micros" => 300_000, "monthly_usd_micros" => 300_000_000)
    expect(stored[1]["quotas"]).to eq({})
    expect(JSON.parse(rows("SELECT outcome FROM runs WHERE run_id = 'r1'")[0][0]))
      .to eq("status" => "succeeded", "spend_usd_micros" => 300_000)
    expect(Fleet::Contracts::RunPlan.from_hash(stored[0]).budget.max_usd_micros).to eq(1_005_000)
    connection.execute("INSERT INTO runs (run_id, team, name, bundle_hash, trigger_id, root_run_id, lineage, " \
                       "status, started_at) VALUES ('r3', 't', 'a', 'v1', 'e3', 'r3', '{}', 'pending', 'x')")
    expect(rows("SELECT spend_usd_micros FROM runs WHERE run_id = 'r3'")).to eq([[0]]) # the default

    migrate(:down)
    expect(rows("SELECT turn, cost_usd FROM costs ORDER BY turn")).to eq([[1, 0.0014], [2, 0.0014], [3, 1.0e-05],
                                                                          [4, 1.0e-06]])
    expect(rows("SELECT run_id, spend_usd FROM runs ORDER BY run_id")).to eq([["r1", 0.3], ["r2", 0.0], ["r3", 0.0]])
    expect(JSON.parse(rows("SELECT plan FROM agent_versions WHERE id = 1")[0][0])["quotas"])
      .to eq("daily_usd" => 0.3, "monthly_usd" => 300.0)

    migrate(:up) # leave the schema as the suite expects it before the transaction rolls back
  end

  it "leaves a run without money fields untouched and skips NULL amounts" do
    migrate(:down)
    connection.execute(<<~SQL.squish)
      INSERT INTO runs (run_id, team, name, bundle_hash, trigger_id, root_run_id, lineage, status, started_at, outcome)
      VALUES ('r1', 't', 'a', 'v1', 'e1', 'r1', '{}', 'failed', 'x', '{"status":"failed"}')
    SQL
    plan = Factories.run_plan.to_h
    plan["budget"] = plan["budget"].except("max_usd_micros")
    plan["quotas"] = { "daily_usd" => nil }
    connection.execute("INSERT INTO agent_versions (team, name, bundle_hash, bundle_uri, plan, active, created_at) " \
                       "VALUES ('t', 'a', 'h', 'u', #{connection.quote(JSON.generate(plan))}, 1, 'x')")
    migrate(:up)
    expect(rows("SELECT outcome FROM runs")).to eq([['{"status":"failed"}']])
    expect(JSON.parse(rows("SELECT plan FROM agent_versions")[0][0])["quotas"]).to eq("daily_usd_micros" => nil)
  end
end
# rubocop:enable RSpec/ExampleLength

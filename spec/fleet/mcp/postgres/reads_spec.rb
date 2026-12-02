# typed: false
# frozen_string_literal: true

require "support/postgres_service"

RSpec.describe Fleet::MCP::Postgres::Reads do
  include_context "with the postgres service"

  describe "query" do
    let(:routes) do
      [[/\ADECLARE/, {}],
       [/\AFETCH FORWARD 2 /, { fields: %w[id amount], values: [["1", "1.10"], ["2", nil]] }],
       [/\AFETCH/, { fields: %w[id], values: [["1"]] }],
       [/\AMOVE/, ->(_) { { cmd_tuples: moved } }],
       [/\Ashow/i, { fields: ["TimeZone"], values: [["UTC"], ["x"], ["y"]] }]]
    end
    let(:moved) { 7 }

    it "reads through a cursor in a READ ONLY transaction, capped, counting the rest" do
      expect(call("query", sql: "select id, amount from orders", max_rows: 2))
        .to eq([false, "id\tamount\n1\t1.10\n2\t\\N\n(2 rows; 7 more not shown: narrow the query or raise max_rows)"])
      expect(pg_sql).to eq(["BEGIN READ ONLY", "SET LOCAL statement_timeout = 30000",
                            "DECLARE fleet_query NO SCROLL CURSOR FOR select id, amount from orders",
                            "FETCH FORWARD 2 FROM fleet_query", "MOVE FORWARD 10000 IN fleet_query", "ROLLBACK"])
      expect(pg_statements[2].last).to eq([])
      expect(leased).to eq(["db-ro"])
    end

    context "when nothing is left past the cap" do
      let(:moved) { 0 }

      it "says nothing more" do
        expect(call("query", sql: "values (1)")).to eq([false, "id\n1\n(1 row)"])
      end
    end

    context "when counting stops" do
      let(:moved) { 10_000 }

      it "says at least" do
        expect(call("query", sql: "table orders").last).to include("at least 10000 more not shown")
      end
    end

    it "runs SHOW as it is, capped" do
      expect(call("query", sql: "show TimeZone", max_rows: 1))
        .to eq([false, "TimeZone\nUTC\n(1 row; 2 more not shown: narrow the query or raise max_rows)"])
      expect(call("query", sql: "show TimeZone").last).to eq("TimeZone\nUTC\nx\ny\n(3 rows)")
    end

    it "refuses statements that are not reads, and empty ones" do
      expect(call("query", sql: "delete from orders"))
        .to eq([true, "postgres.query runs one read-only SELECT, WITH, VALUES, TABLE or SHOW statement, not DELETE"])
      expect(call("query", sql: "explain select 1").last).to end_with("not EXPLAIN; use explain for a plan")
      expect(call("query", sql: " -- nothing")).to eq([true, "postgres.query: sql is required"])
      expect(connected).to be_empty
    end
  end

  context "when Postgres refuses the statement" do
    let(:routes) do
      [[/\ADECLARE/, pg_error(PG::SyntaxError, "cannot insert multiple commands into a prepared statement", "42601")]]
    end

    it "answers a tool error worded for the model" do
      expect(call("query", sql: "select 1; drop table orders"))
        .to eq([true, "postgres.query: one statement per call; multiple statements are refused"])
      expect(conn).to have_received(:close)
    end
  end

  describe "explain" do
    let(:routes) { [[/\AEXPLAIN/, { fields: ["QUERY PLAN"], values: [["Seq Scan on orders"], ["  Filter: x"]] }]] }

    it "plans without running, never with ANALYZE" do
      expect(call("explain", sql: "select * from orders")).to eq([false, "Seq Scan on orders\n  Filter: x"])
      expect(pg_sql[2]).to eq("EXPLAIN (FORMAT TEXT) select * from orders")
      call("explain", sql: "select 1", verbose: true)
      expect(pg_sql.grep(/EXPLAIN/).last).to eq("EXPLAIN (FORMAT TEXT, VERBOSE) select 1")
      expect(call("explain", sql: "EXPLAIN ANALYZE select 1"))
        .to eq([true, "postgres.explain never runs ANALYZE (it would execute the statement): pass the statement " \
                      "alone, without EXPLAIN"])
      expect(call("explain", sql: "analyze orders").first).to be(true)
    end
  end

  describe "tables" do
    let(:pins) { { "target" => "db.internal:6432/payments", "schema" => %w[payments audit] } }
    let(:routes) do
      [[/FROM pg_class c JOIN pg_namespace n/,
        lambda { |params|
          rows = params[2] == 1 ? [["payments", "orders", "table", "1200", "64 kB", "3"]] : []
          { fields: %w[schema name kind approx_rows size total], values: rows }
        }]]
    end

    it "lists the agent's schemas, with the count of the rest" do
      expect(call("tables", limit: 1))
        .to eq([false, "schema\tname\tkind\tapprox_rows\tsize\npayments\torders\ttable\t1200\t64 kB\n" \
                       "(1 row; 2 more not shown: narrow the query or raise max_rows)"])
      expect(pg_params(/FROM pg_class c JOIN/)).to eq(["{payments,audit}", nil, 1])
      expect(pg_sql[2]).to eq('SET LOCAL search_path = "payments", "audit"')
      expect(call("tables", schema: "audit",
                            name_like: "%ord%").last).to eq("schema\tname\tkind\tapprox_rows\tsize\n(0 rows)")
      expect(pg_params(/FROM pg_class c JOIN/)).to eq(["{audit}", "%ord%", 200])
      expect(call("tables", schema: "public")).to eq([true, "postgres.tables: schema must be one of " \
                                                            '["payments","audit"]'])
    end
  end

  context "without pins" do
    let(:pins) { {} }
    let(:routes) { [[/FROM pg_class c JOIN pg_namespace n/, { fields: %w[a b c d e f], values: [] }]] }

    it "lists every schema" do
      call("tables")
      expect(pg_params(/FROM pg_class c JOIN/)).to eq([nil, nil, 200])
    end
  end

  describe "describe_table" do
    let(:pins) { { "target" => "db.internal:6432/payments", "schema" => "payments" } }
    let(:head) { ["payments", "orders", "table", "1200", "64 kB", "Customer orders", "16384"] }
    let(:routes) do
      [[/to_regclass/, ->(_) { { values: head ? [head] : [] } }],
       [/FROM pg_attribute/, { values: [["id", "bigint", "t", nil, "a", ""],
                                        ["total", "numeric(12,2)", "t", "0", "", ""],
                                        ["note", "text", "f", nil, "", ""],
                                        ["cents", "bigint", "f", "(total * 100)", "", "s"]] }],
       [/FROM pg_index/, { values: [["orders_pkey", "CREATE UNIQUE INDEX orders_pkey ON payments.orders (id)", "t"],
                                    ["orders_x", "CREATE INDEX orders_x ON payments.orders (note)", "f"]] }],
       [/FROM pg_constraint/, { values: [["orders_pkey", "PRIMARY KEY (id)"]] }]]
    end

    it "describes columns, indexes, constraints, rows and size" do
      expect(call("describe_table", table: "orders")).to eq([false, <<~TEXT.chomp])
        payments.orders (table, ~1200 rows, 64 kB)
        comment: Customer orders
        columns:
          id  bigint  not null  identity
          total  numeric(12,2)  not null  default 0
          note  text
          cents  bigint  generated as (total * 100)
        indexes:
          orders_pkey: CREATE UNIQUE INDEX orders_pkey ON payments.orders (id)
          orders_x: CREATE INDEX orders_x ON payments.orders (note) (INVALID)
        constraints:
          orders_pkey: PRIMARY KEY (id)
      TEXT
      expect(pg_statements[3]).to eq([described_class::TABLE_SQL, ['"payments"."orders"']])
      call("describe_table", table: '"Orders"')
      expect(pg_params(/to_regclass/)).to eq(['"payments"."Orders"'])
    end

    it "refuses a missing table, or no table" do
      expect(call("describe_table", table: "")).to eq([true, "postgres.describe_table: table is required"])
    end

    context "when the table is not there" do
      let(:head) { nil }

      it "says so" do
        expect(call("describe_table", table: "ghost"))
          .to eq([true, 'postgres.describe_table: no table "payments"."ghost" (visible to this credential)'])
      end
    end
  end

  context "when describe_table resolves through the search_path" do
    let(:pins) { { "target" => "db.internal:6432/payments", "schema" => %w[payments] } }
    let(:routes) do
      [[/to_regclass/, { values: [["pg_catalog", "pg_class", "table", nil, "1 MB", nil, "1259"]] }],
       [/FROM pg_attribute/, { values: [] }], [/FROM pg_index/, { values: [] }],
       [/FROM pg_constraint/, { values: [] }]]
    end

    it "refuses a table outside the agent's schemas" do
      expect(call("describe_table", table: "pg_class"))
        .to eq([true, "postgres.describe_table: schema pg_catalog is outside this agent's schemas (payments)"])
      expect(pg_statements[3].last).to eq(["pg_class"])
    end
  end

  context "when describe_table names no pinned schema" do
    let(:pins) { {} }
    let(:routes) do
      [[/to_regclass/, { values: [["public", "t", "view", nil, "0 bytes", nil, "1"]] }],
       [/FROM pg_attribute/, { values: [] }], [/FROM pg_index/, { values: [] }],
       [/FROM pg_constraint/, { values: [] }]]
    end

    it "says when the row count is unknown and leaves out empty sections" do
      expect(call("describe_table", table: "t"))
        .to eq([false, "public.t (view, row count unknown (never analyzed), 0 bytes)\ncolumns:"])
    end
  end
end

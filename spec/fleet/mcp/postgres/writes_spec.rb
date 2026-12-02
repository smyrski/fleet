# typed: false
# frozen_string_literal: true

require "support/postgres_service"

RSpec.describe Fleet::MCP::Postgres::Writes do
  include_context "with the postgres service"

  let(:signal) { [%w[42 app checkout true]] }
  let(:why) { [] }
  let(:routes) do
    [[/pg_(cancel|terminate)_backend\(a\.pid\)/, ->(_) { { values: signal } }],
     [/FROM pg_stat_activity WHERE pid/, ->(_) { { values: why } }],
     [/\Aupdate/, { cmd_status: "UPDATE 3", cmd_tuples: 3 }],
     [/\Adelete/, { fields: %w[id], values: [["7"]], cmd_status: "DELETE 1", cmd_tuples: 1 }],
     [/\Ainsert/, { fields: %w[id], values: Array.new(25) do |i|
       [i.to_s]
     end, cmd_status: "INSERT 0 25", cmd_tuples: 25 }]]
  end
  let(:cancel_args) do
    { "pid" => 42, "backend_start" => "2026-11-13 10:00:00.1+00", "query_start" => "2026-11-13 11:59:00+00" }
  end

  define_method(:approved) do |tool, args, key: "run_1:1:toolu_1"|
    context(token: approve(tool, args), key: key)
  end

  describe "cancel_backend" do
    it "cancels only the session and query the caller saw, with the write credential, once per approval" do
      ctx = approved("cancel_backend", cancel_args)
      expect(call("cancel_backend", ctx, **cancel_args.transform_keys(&:to_sym)))
        .to eq([false, "cancelled the query of pid 42 (user app, application checkout)"])
      expect(pg_sql.grep(/pg_cancel_backend/).size).to eq(1)
      expect(pg_params(/pg_cancel_backend/)).to eq([42, "2026-11-13 10:00:00.1+00", "2026-11-13 11:59:00+00", true])
      expect(leased).to eq(["db-rw"])
      expect(pg_sql).not_to include("BEGIN")
    end

    it "needs the session's backend_start and query_start" do
      ctx = approved("cancel_backend", { "pid" => 42, "backend_start" => "x" })
      expect(call("cancel_backend", ctx, pid: 42, backend_start: "x"))
        .to eq([true, "postgres.cancel_backend: query_start is required (from activity or locks)"])
    end

    context "when the signal is not accepted" do
      let(:signal) { [%w[42 app checkout false]] }

      it "says so" do
        expect(call("cancel_backend", approved("cancel_backend", cancel_args), **cancel_args.transform_keys(&:to_sym)))
          .to eq([false, "pid 42 did not accept the signal (pg_cancel_backend returned false)"])
      end
    end
  end

  describe "cancel_backend when the session moved on" do
    let(:signal) { [] }

    {
      [] => "no session has pid 42 now (it already ended)",
      [%w[false false bs qs active]] => "pid 42 is a session of another database",
      [["true", "false", nil, nil, nil]] =>
        "this credential cannot see pid 42's session (its role needs pg_read_all_stats, or pg_monitor, to signal " \
        "other roles' sessions)",
      [["true", "false", "2026-11-13 11:00:00+00", "qs", "active"]] =>
          "pid 42 is now another session (backend_start 2026-11-13 11:00:00+00)",
      [%w[true true bs qs idle]] => "pid 42 is idle; its query already finished",
      [["true", "true", "bs", "2026-11-13 12:00:00+00", "active"]] =>
          "pid 42 runs another query now (query_start 2026-11-13 12:00:00+00, not 2026-11-13 11:59:00+00)"
    }.each do |rows, reason|
      context "with #{reason}" do
        let(:why) { rows }

        it "does nothing and says why" do
          expect(call("cancel_backend", approved("cancel_backend", cancel_args),
                      **cancel_args.transform_keys(&:to_sym))).to eq([false, "nothing done: #{reason}"])
          expect(pg_params(/FROM pg_stat_activity WHERE pid/)).to eq([42, "2026-11-13 10:00:00.1+00"])
        end
      end
    end
  end

  describe "terminate_backend" do
    let(:args) { { "pid" => 42, "backend_start" => "2026-11-13 10:00:00.1+00" } }

    it "always needs the call's approval token, and terminates once" do
      expect(call("terminate_backend", context(token: nil), **args.transform_keys(&:to_sym)))
        .to eq([true, "postgres.terminate_backend needs this call's approval token; none was sent"])
      expect(connected).to be_empty

      token = approve("terminate_backend", args)
      first = call("terminate_backend", context(token: token), **args.transform_keys(&:to_sym))
      expect(first).to eq([false, "terminated pid 42 (user app, application checkout)"])
      expect(pg_params(/pg_terminate_backend/)).to eq([42, "2026-11-13 10:00:00.1+00", nil, false])
      # A retry of the same attempt gets the recorded answer without signalling again.
      expect(call("terminate_backend", context(token: token), **args.transform_keys(&:to_sym))).to eq(first)
      expect(pg_sql.grep(/pg_terminate_backend/).size).to eq(1)
      # Another attempt with the spent token is refused.
      expect(call("terminate_backend", context(token: token, key: "other"), **args.transform_keys(&:to_sym)).last)
        .to include("not valid for this call")
    end

    context "with an ungated write credential" do
      let(:gated) { false }

      it "still refuses without the token" do
        expect(call("terminate_backend", **args.transform_keys(&:to_sym)).last).to include("needs this call's approval")
      end
    end
  end

  describe "execute" do
    it "runs one statement in its own committed transaction, once per approval" do
      args = { "sql" => "update orders set state = 'void' where id in (1, 2, 3) and state = 'open'" }
      token = approve("execute", args)
      expect(call("execute", context(token: token), **args.transform_keys(&:to_sym)))
        .to eq([false, "UPDATE 3 (3 rows affected)"])
      expect(pg_sql).to eq(["BEGIN", "SET LOCAL statement_timeout = 30000", args["sql"], "COMMIT"])
      expect(call("execute", context(token: token),
                  **args.transform_keys(&:to_sym)).last).to eq("UPDATE 3 (3 rows affected)")
      expect(pg_sql.count(args["sql"])).to eq(1)
      expect(leased).to eq(["db-rw"])
    end

    it "shows returned rows, capped" do
      args = { "sql" => "insert into t select g from generate_series(1, 25) g returning id" }
      text = call("execute", context(token: approve("execute", args)), **args.transform_keys(&:to_sym)).last
      expect(text).to start_with("INSERT 0 25 (25 rows affected)\nid\n0\n")
      expect(text).to end_with("(20 rows; 5 more not shown: narrow the query or raise max_rows)")
    end

    it "shows a few returned rows whole" do
      args = { "sql" => "delete from t where id = 7 returning id" }
      expect(call("execute", context(token: approve("execute", args)), **args.transform_keys(&:to_sym)).last)
        .to eq("DELETE 1 (1 rows affected)\nid\n7\n(1 row)")
    end

    it "refuses transaction control and empty statements" do
      args = { "sql" => "COMMIT" }
      expect(call("execute", context(token: approve("execute", args)), **args.transform_keys(&:to_sym)))
        .to eq([true, "postgres.execute: COMMIT is transaction control or session state; execute runs one " \
                      "statement in a transaction of its own"])
      empty = { "sql" => "" }
      expect(call("execute", context(token: approve("execute", empty, call_id: "toolu_2"), call_id: "toolu_2"),
                  **empty.transform_keys(&:to_sym)))
        .to eq([true, "postgres.execute: sql is required"])
      expect(connected).to be_empty
    end
  end

  context "when the statement fails" do
    let(:routes) { [[/\Adelete/, pg_error(PG::ForeignKeyViolation, "update or delete violates a foreign key", "23503")]] }

    it "rolls back by closing, and answers the server's message" do
      args = { "sql" => "delete from customers where id = 1" }
      expect(call("execute", context(token: approve("execute", args)), **args.transform_keys(&:to_sym)))
        .to eq([true, "postgres.execute: update or delete violates a foreign key (SQLSTATE 23503)"])
      expect(pg_sql).not_to include("COMMIT")
      expect(conn).to have_received(:close)
    end
  end
end

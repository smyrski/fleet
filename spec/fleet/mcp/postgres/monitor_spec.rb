# typed: false
# frozen_string_literal: true

require "support/postgres_service"

RSpec.describe Fleet::MCP::Postgres::Monitor do
  include_context "with the postgres service"

  describe "activity" do
    let(:routes) do
      [[/FROM pg_stat_activity a\n/,
        { fields: %w[pid user state query], values: [["42", "app", "active", "select 1"]] }]]
    end

    it "lists busy sessions by default, filtered and capped as asked" do
      expect(call("activity")).to eq([false, "pid\tuser\tstate\tquery\n42\tapp\tactive\tselect 1\n(1 row)"])
      expect(pg_sql.grep(/pg_stat_activity/).last).to include("AND (a.state IS DISTINCT FROM 'idle')")
      expect(pg_params(/pg_stat_activity/)).to eq([200, nil, 50])
      call("activity", state: "idle_in_transaction", min_duration_seconds: 30, query_chars: 5, limit: 900)
      expect(pg_sql.grep(/pg_stat_activity/).last).to include("AND (a.state LIKE 'idle in transaction%')")
      expect(pg_params(/pg_stat_activity/)).to eq([20, 30, 500])
      expect(call("activity", state: "asleep"))
        .to eq([true, 'postgres.activity: state must be one of ["busy","active","idle","idle_in_transaction","all"]'])
    end
  end

  context "when activity is called without the catalog's enum" do
    it "refuses an unknown state itself" do
      scope = scope_for("activity", state: "asleep")
      expect { described_class.new(database: database, scope: scope).activity }
        .to raise_error(Fleet::MCP::Postgres::Error,
                        "postgres.activity: state must be one of busy, active, idle, idle_in_transaction, all")
    end
  end

  describe "locks" do
    let(:sessions) do
      [["10", "{}", "app", "idle in transaction", "00:01:00", "00:00:59", "bs10", "qs10", "update t", nil],
       ["11", "{10}", "app", "active", "00:00:30", "00:00:30", "bs11", "qs11", "update t",
        "ShareLock on transactionid"],
       ["12", "{11,99}", "job", "active", "00:00:10", "00:00:10", "bs12", "qs12", "lock table t", nil],
       ["13", "{}", "app", "idle", nil, nil, "bs13", "qs13", "select 1", nil]]
    end
    let(:routes) { [[/pg_blocking_pids/, ->(_) { { values: sessions } }]] }

    it "prints the blocking tree from its roots" do
      error, text = call("locks")
      expect(error).to be(false)
      expect(text.lines.map(&:rstrip)).to eq(
        ["waiting sessions: 2; blocking at the root: 2",
         "pid 10 blocks: user=app state=idle in transaction xact_age=00:01:00 query_age=00:00:59 backend_start=bs10 " \
         "query_start=qs10 query: update t",
         "  pid 11 waits for ShareLock on transactionid: user=app state=active xact_age=00:00:30 query_age=00:00:30 " \
         "backend_start=bs11 query_start=qs11 query: update t",
         "    pid 12 waits for a lock: user=job state=active xact_age=00:00:10 query_age=00:00:10 backend_start=bs12 " \
         "query_start=qs12 query: lock table t",
         "pid 99 (not in this database)",
         "  pid 12 (already shown above: a lock cycle)"]
      )
      expect(pg_params(/pg_blocking_pids/)).to eq([200])
    end

    context "when nobody waits" do
      let(:sessions) { [["13", "{}", "app", "idle", nil, nil, "bs", "qs", "select 1", nil]] }

      it "says so" do
        expect(call("locks")).to eq([false, "no session in this database is waiting on a lock held by another"])
      end
    end

    context "when the sessions wait on each other" do
      let(:sessions) do
        [["20", "{21}", "a", "active", nil, nil, "b", "q", "x", nil],
         ["21", "{20}", "a", "active", nil, nil, "b", "q", "y", nil]]
      end

      it "still shows the cycle" do
        lines = call("locks").last.lines.map(&:rstrip)
        expect(lines.first).to eq("waiting sessions: 2; blocking at the root: 0")
        expect(lines[1]).to start_with("pid 20 blocks")
        expect(lines[2]).to start_with("  pid 21 waits for a lock")
        expect(lines[3]).to eq("    pid 20 (already shown above: a lock cycle)")
      end
    end
  end

  describe "slow_queries" do
    let(:extension) { [["public"]] }
    let(:statements) { { fields: %w[calls total_ms mean_ms rows query], values: [["3", "900", "300.0", "3", "q"]] } }
    let(:routes) do
      [[/FROM pg_extension/, ->(_) { { values: extension } }],
       [/current_database\(\)\z/, { values: [["payments"]] }],
       [/pg_stat_statements s/, ->(_) { statements }]]
    end

    it "reads pg_stat_statements for this database, by the asked order" do
      expect(call("slow_queries"))
        .to eq([false, "calls\ttotal_ms\tmean_ms\trows\tquery\n3\t900\t300.0\t3\tq\n(1 row)"])
      sql = pg_sql.grep(/pg_stat_statements s/).last
      expect(sql).to include("round(s.total_exec_time)::bigint AS total_ms", '"public".pg_stat_statements s',
                             "ORDER BY total_ms DESC")
      call("slow_queries", sort: "calls", limit: 5)
      expect(pg_sql.grep(/pg_stat_statements s/).last).to include("ORDER BY calls DESC")
      expect(pg_params(/pg_stat_statements s/)).to eq([200, 5])
      expect(call("slow_queries", sort: "rows").first).to be(true)
    end

    it "refuses an unknown order without the catalog's enum" do
      scope = scope_for("slow_queries", sort: "rows")
      expect { described_class.new(database: database, scope: scope).slow_queries }
        .to raise_error(Fleet::MCP::Postgres::Error, "postgres.slow_queries: sort must be one of total_time, " \
                                                     "mean_time, calls")
    end

    context "when the server is older than 13" do
      let(:conn) { fake_pg(routes, server_version: 120_015) }

      it "uses the old column names" do
        call("slow_queries", sort: "mean_time")
        expect(pg_sql.grep(/pg_stat_statements s/).last).to include("round(s.total_time)", "s.mean_time::numeric",
                                                                    "ORDER BY mean_ms DESC")
      end
    end

    context "when the extension is not installed" do
      let(:extension) { [] }

      it "says so plainly" do
        expect(call("slow_queries"))
          .to eq([false, "pg_stat_statements is not installed in database payments, so there is no history of " \
                         "slow statements. A DBA can enable it (shared_preload_libraries = 'pg_stat_statements', " \
                         "a restart, then CREATE EXTENSION pg_stat_statements). Use activity for what runs now."])
      end
    end

    context "when the extension is installed but not loaded" do
      let(:statements) do
        pg_error(PG::ObjectNotInPrerequisiteState, "pg_stat_statements must be loaded via shared_preload_libraries",
                 "55000")
      end

      it "says so plainly" do
        expect(call("slow_queries").last).to start_with("pg_stat_statements is installed but not loaded")
      end
    end
  end

  describe "replication" do
    let(:recovery) { "f" }
    let(:standbys) { [] }
    let(:slots) { [] }
    let(:receiver) { [] }
    let(:routes) do
      [[/pg_is_in_recovery/, ->(_) { { values: [[recovery]] } }],
       [/FROM pg_stat_replication/, ->(_) { { fields: %w[standby replay_lag_bytes], values: standbys } }],
       [/FROM pg_replication_slots/, ->(_) { { fields: %w[slot retained_bytes], values: slots } }],
       [/pg_last_xact_replay_timestamp/,
        { fields: %w[replay_delay replay_backlog_bytes], values: [["00:00:02", "0"]] }],
       [/FROM pg_stat_wal_receiver/, ->(_) { { fields: %w[status sender_host], values: receiver } }]]
    end

    it "reports a primary with no standby" do
      expect(call("replication")).to eq([false, "primary (not in recovery)\nno standby is streaming from this server"])
    end

    context "with standbys and slots" do
      let(:standbys) { [%w[replica-1 4096]] }
      let(:slots) { [%w[replica_1 8192]] }

      it "reports each standby's lag and each slot's retained WAL" do
        expect(call("replication").last).to eq(
          "primary (not in recovery)\nstandbys:\nstandby\treplay_lag_bytes\nreplica-1\t4096\n(1 row)\n" \
          "replication slots:\nslot\tretained_bytes\nreplica_1\t8192\n(1 row)"
        )
      end
    end

    context "when the server is a replica" do
      let(:recovery) { "t" }

      it "reports replay delay, and that no receiver runs" do
        text = call("replication").last
        expect(text).to start_with("replica (in recovery); replay_delay is the age")
        expect(text).to include("replay_delay\treplay_backlog_bytes\n00:00:02\t0\n(1 row)",
                                "no WAL receiver is running")
      end
    end

    context "when the replica has a WAL receiver" do
      let(:recovery) { "t" }
      let(:receiver) { [%w[streaming primary.internal]] }

      it "shows it" do
        expect(call("replication").last)
          .to end_with("WAL receiver:\nstatus\tsender_host\nstreaming\tprimary.internal\n(1 row)")
      end
    end
  end
end

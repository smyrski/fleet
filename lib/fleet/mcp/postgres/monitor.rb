# typed: strict
# frozen_string_literal: true

require "pg"
require "sorbet-runtime"
require "fleet/mcp/postgres/database"
require "fleet/mcp/postgres/scope"
require "fleet/mcp/postgres/shape"
require "fleet/mcp/postgres/lock_tree"

module Fleet
  module MCP
    module Postgres
      # activity, locks, slow_queries and replication: the server's own views, read in a
      # READ ONLY transaction as the read binding's user. Seeing other users' sessions and
      # statements in full needs pg_monitor (pg_read_all_stats); without it Postgres shows
      # "<insufficient privilege>" in their place.
      class Monitor
        extend T::Sig

        DEFAULT_QUERY_CHARS = 200
        MAX_QUERY_CHARS = 2000
        DEFAULT_ROWS = 50
        MAX_ROWS = 500
        QUERY = "left(regexp_replace(%<col>s, '\\s+', ' ', 'g'), $1::int)"
        STATES = T.let({ "active" => "a.state = 'active'", "idle" => "a.state = 'idle'",
                         "idle_in_transaction" => "a.state LIKE 'idle in transaction%'",
                         "all" => "true" }.freeze, T::Hash[String, String])
        ACTIVITY_SQL = T.let(<<~SQL.freeze, String)
          SELECT a.pid, a.usename AS user, a.application_name AS application, a.client_addr::text AS client,
                 a.state, concat_ws(':', a.wait_event_type, a.wait_event) AS waiting,
                 date_trunc('second', now() - a.xact_start)::text AS xact_age,
                 date_trunc('second', now() - a.query_start)::text AS query_age,
                 a.backend_start::text AS backend_start, a.query_start::text AS query_start,
                 #{format(QUERY, col: 'a.query')} AS query
          FROM pg_stat_activity a
          WHERE a.datname = current_database() AND a.pid <> pg_backend_pid() AND a.backend_type = 'client backend'
            AND (%<state>s) AND ($2::int IS NULL OR now() - a.query_start >= make_interval(secs => $2::int))
          ORDER BY a.xact_start NULLS LAST, a.query_start NULLS LAST LIMIT $3::int
        SQL
        LOCKS_SQL = T.let(<<~SQL.freeze, String)
          SELECT a.pid, pg_blocking_pids(a.pid)::text AS blocked_by, a.usename, a.state,
                 date_trunc('second', now() - a.xact_start)::text AS xact_age,
                 date_trunc('second', now() - a.query_start)::text AS query_age,
                 a.backend_start::text, a.query_start::text, #{format(QUERY, col: 'a.query')} AS query,
                 (SELECT string_agg(l.mode || ' on ' || coalesce(l.relation::regclass::text, l.locktype), ', '
                                    ORDER BY l.mode)
                  FROM pg_locks l WHERE l.pid = a.pid AND NOT l.granted) AS waiting_for
          FROM pg_stat_activity a
          WHERE a.datname = current_database() AND a.pid <> pg_backend_pid()
        SQL
        EXTENSION_SQL = <<~SQL
          SELECT n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
          WHERE e.extname = 'pg_stat_statements'
        SQL
        SORTS = T.let({ "total_time" => "total_ms", "mean_time" => "mean_ms", "calls" => "calls" }.freeze,
                      T::Hash[String, String])
        PRIMARY_SQL = <<~SQL
          SELECT application_name AS standby, client_addr::text AS client, state, sync_state,
                 pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)::bigint AS replay_lag_bytes,
                 write_lag::text, flush_lag::text, replay_lag::text
          FROM pg_stat_replication ORDER BY application_name
        SQL
        SLOTS_SQL = <<~SQL
          SELECT slot_name AS slot, slot_type AS type, active,
                 pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)::bigint AS retained_bytes
          FROM pg_replication_slots ORDER BY slot_name
        SQL
        REPLICA_SQL = <<~SQL
          SELECT date_trunc('millisecond', now() - pg_last_xact_replay_timestamp())::text AS replay_delay,
                 pg_last_wal_receive_lsn()::text AS received_lsn, pg_last_wal_replay_lsn()::text AS replayed_lsn,
                 pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn())::bigint AS replay_backlog_bytes,
                 pg_is_wal_replay_paused()::text AS replay_paused
        SQL
        RECEIVER_SQL = <<~SQL
          SELECT status, sender_host, sender_port::text,
                 date_trunc('second', now() - last_msg_receipt_time)::text AS since_last_message
          FROM pg_stat_wal_receiver
        SQL

        sig { params(database: Database, scope: Scope).void }
        def initialize(database:, scope:)
          @database = database
          @scope = scope
        end

        # Client sessions in this database, oldest transaction first, this call's own session
        # left out. Pass a row's pid, backend_start and query_start to cancel_backend or
        # terminate_backend.
        sig { returns(String) }
        def activity
          state = (@scope.args["state"] || "busy").to_s
          condition = state == "busy" ? "a.state IS DISTINCT FROM 'idle'" : STATES[state]
          raise Error, "#{@scope.label}: state must be one of busy, #{STATES.keys.join(', ')}" if condition.nil?

          @database.read(@scope) do |conn|
            result = conn.exec_params(format(ACTIVITY_SQL, state: condition),
                                      [query_chars, @scope.args["min_duration_seconds"]&.then { |v| Integer(v) },
                                       rows_limit])
            Shape.table(result.fields, result.values)
          end
        end

        # Who blocks whom: each blocking session not itself blocked, with the sessions waiting
        # on it indented beneath (pg_blocking_pids).
        sig { returns(String) }
        def locks
          @database.read(@scope) do |conn|
            rows = conn.exec_params(LOCKS_SQL, [query_chars]).values
            LockTree.render(rows.to_h { |row| [Integer(row[0].to_s, 10), row] })
          end
        end

        # The statements with the most total (or mean) time or calls, from pg_stat_statements
        # in this database; says so plainly when the extension is not installed.
        sig { returns(String) }
        def slow_queries
          sort = (@scope.args["sort"] || "total_time").to_s
          column = SORTS[sort] || raise(Error, "#{@scope.label}: sort must be one of #{SORTS.keys.join(', ')}")
          @database.read(@scope) do |conn|
            schema = conn.exec(EXTENSION_SQL).values.first&.first
            next not_installed(conn) if schema.nil?

            begin
              result = conn.exec_params(statements_sql(conn, schema, column), [query_chars, rows_limit])
            rescue PG::ObjectNotInPrerequisiteState
              next "pg_stat_statements is installed but not loaded (shared_preload_libraries needs " \
                   "pg_stat_statements and a restart), so there are no statement statistics to read."
            end
            Shape.table(result.fields, result.values)
          end
        end

        # Replication lag: on a primary, each standby's lag and the slots' retained WAL; on a
        # replica, how far replay is behind.
        sig { returns(String) }
        def replication
          @database.read(@scope) do |conn|
            if conn.exec("SELECT pg_is_in_recovery()").getvalue(0, 0) == "t"
              replica(conn)
            else
              primary(conn)
            end
          end
        end

        private

        sig { returns(Integer) }
        def query_chars
          value = @scope.args["query_chars"]
          value.nil? ? DEFAULT_QUERY_CHARS : Integer(value).clamp(20, MAX_QUERY_CHARS)
        end

        sig { returns(Integer) }
        def rows_limit
          value = @scope.args["limit"]
          value.nil? ? DEFAULT_ROWS : Integer(value).clamp(1, MAX_ROWS)
        end

        sig { params(conn: PG::Connection).returns(String) }
        def not_installed(conn)
          database = conn.exec("SELECT current_database()").getvalue(0, 0)
          "pg_stat_statements is not installed in database #{database}, so there is no history of slow " \
            "statements. A DBA can enable it (shared_preload_libraries = 'pg_stat_statements', a restart, then " \
            "CREATE EXTENSION pg_stat_statements). Use activity for what runs now."
        end

        # pg_stat_statements' columns were renamed in Postgres 13 (total_time -> total_exec_time).
        sig { params(conn: PG::Connection, schema: String, column: String).returns(String) }
        def statements_sql(conn, schema, column)
          prefix = conn.server_version >= 130_000 ? "_exec" : ""
          <<~SQL
            SELECT s.calls, round(s.total#{prefix}_time)::bigint AS total_ms,
                   round(s.mean#{prefix}_time::numeric, 1)::text AS mean_ms, s.rows,
                   #{format(QUERY, col: 's.query')} AS query
            FROM #{PG::Connection.quote_ident(schema)}.pg_stat_statements s
            WHERE s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
            ORDER BY #{column} DESC NULLS LAST LIMIT $2::int
          SQL
        end

        sig { params(conn: PG::Connection).returns(String) }
        def primary(conn)
          standbys = conn.exec(PRIMARY_SQL)
          slots = conn.exec(SLOTS_SQL)
          lines = ["primary (not in recovery)"]
          lines << if standbys.ntuples.zero?
                     "no standby is streaming from this server"
                   else
                     "standbys:\n#{Shape.table(standbys.fields, standbys.values)}"
                   end
          lines << "replication slots:\n#{Shape.table(slots.fields, slots.values)}" unless slots.ntuples.zero?
          lines.join("\n")
        end

        sig { params(conn: PG::Connection).returns(String) }
        def replica(conn)
          replay = conn.exec(REPLICA_SQL)
          receiver = conn.exec(RECEIVER_SQL)
          lines = ["replica (in recovery); replay_delay is the age of the last replayed transaction, so it also " \
                   "grows while the primary is idle",
                   Shape.table(replay.fields, replay.values)]
          lines << if receiver.ntuples.zero?
                     "no WAL receiver is running (replaying from archive, or disconnected)"
                   else
                     "WAL receiver:\n#{Shape.table(receiver.fields, receiver.values)}"
                   end
          lines.join("\n")
        end
      end
    end
  end
end

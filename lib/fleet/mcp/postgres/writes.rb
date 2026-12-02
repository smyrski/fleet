# typed: strict
# frozen_string_literal: true

require "pg"
require "sorbet-runtime"
require "fleet/mcp/postgres/database"
require "fleet/mcp/postgres/scope"
require "fleet/mcp/postgres/shape"
require "fleet/mcp/postgres/sql"

module Fleet
  module MCP
    module Postgres
      # cancel_backend, terminate_backend and execute, each inside Scope#write (at most once
      # per approval, RunContext#once) with the write binding's per-run user.
      #
      # A crash between the effect and its recorded result makes the platform run the call
      # again. cancel_backend and terminate_backend are safe to repeat: they signal a backend
      # only while it is the session the caller saw (same pid, backend_start and, to cancel,
      # query_start), checked and signalled in one statement, so a repeat finds the session
      # gone or its query finished and does nothing. `execute` cannot recognise its own
      # earlier commit without a marker table on the customer's database, which the service
      # never creates: it is at most once through RunContext#once only, and authors should
      # give it idempotent SQL (a WHERE that no longer matches once applied, ON CONFLICT DO
      # NOTHING) so the narrow crash window repeats harmlessly.
      class Writes
        extend T::Sig

        RETURNED_ROWS = 20
        SIGNAL_SQL = <<~SQL
          SELECT a.pid, a.usename, a.application_name, %<function>s(a.pid)::text AS signalled
          FROM pg_stat_activity a
          WHERE a.pid = $1::int AND a.datname = current_database() AND a.pid <> pg_backend_pid()
            AND a.backend_start = $2::timestamptz AND ($3::timestamptz IS NULL OR a.query_start = $3::timestamptz)
            AND (NOT $4::bool OR a.state IS DISTINCT FROM 'idle')
        SQL
        WHY_SQL = <<~SQL
          SELECT coalesce(datname = current_database(), false)::text,
                 coalesce(backend_start = $2::timestamptz, false)::text, backend_start::text,
                 query_start::text, state
          FROM pg_stat_activity WHERE pid = $1::int
        SQL

        sig { params(database: Database, scope: Scope).void }
        def initialize(database:, scope:)
          @database = database
          @scope = scope
        end

        # Cancels the session's running query (pg_cancel_backend), only while the session is
        # the one with this backend_start and still runs the query that started at query_start.
        sig { returns(String) }
        def cancel_backend
          signal("pg_cancel_backend", "cancelled the query of", query_start: required("query_start"))
        end

        # Ends the session (pg_terminate_backend), only while the pid is still the session
        # with this backend_start.
        sig { returns(String) }
        def terminate_backend
          signal("pg_terminate_backend", "terminated", query_start: nil)
        end

        # One data-changing statement in a transaction of its own, committed: the command tag,
        # the rows affected, and any rows it returned (RETURNING).
        sig { returns(String) }
        def execute
          sql = @scope.args["sql"].to_s
          keyword = Sql.keyword(sql)
          raise Error, "#{@scope.label}: sql is required" if keyword.nil?
          if Sql::CONTROL.include?(keyword)
            raise Error, "#{@scope.label}: #{keyword} is transaction control or session state; execute runs one " \
                         "statement in a transaction of its own"
          end

          @scope.write do
            @database.write(@scope) do |conn|
              result = conn.exec_params(sql, [])
              summary = "#{result.cmd_status} (#{result.cmd_tuples} rows affected)"
              next summary if result.nfields.zero?

              rows = result.values
              more = rows.size > RETURNED_ROWS ? (rows.size - RETURNED_ROWS).to_s : nil
              "#{summary}\n#{Shape.table(result.fields, rows.first(RETURNED_ROWS), more: more)}"
            end
          end
        end

        private

        sig { params(name: String).returns(String) }
        def required(name)
          value = @scope.args[name].to_s
          raise Error, "#{@scope.label}: #{name} is required (from activity or locks)" if value.empty?

          value
        end

        sig { params(function: String, verb: String, query_start: T.nilable(String)).returns(String) }
        def signal(function, verb, query_start:)
          pid = Integer(@scope.args["pid"])
          backend_start = required("backend_start")
          @scope.write do
            @database.session(@scope) do |conn|
              row = conn.exec_params(format(SIGNAL_SQL, function: function),
                                     [pid, backend_start, query_start, !query_start.nil?]).values.first
              next why_not(conn, pid, backend_start, query_start) if row.nil?
              next "pid #{pid} did not accept the signal (#{function} returned false)" unless row[3] == "true"

              "#{verb} pid #{pid} (user #{row[1]}, application #{Shape.cell(row[2])})"
            end
          end
        end

        sig do
          params(conn: PG::Connection, pid: Integer, backend_start: String, query_start: T.nilable(String))
            .returns(String)
        end
        def why_not(conn, pid, backend_start, query_start)
          here, same, started, queried, state = conn.exec_params(WHY_SQL, [pid, backend_start]).values.first
          reason = if here.nil? then "no session has pid #{pid} now (it already ended)"
                   elsif here != "true" then "pid #{pid} is a session of another database"
                   elsif started.nil? then "this credential cannot see pid #{pid}'s session (its role needs " \
                     "pg_read_all_stats, or pg_monitor, to signal other roles' sessions)"
                   elsif same != "true" then "pid #{pid} is now another session (backend_start #{started})"
                   elsif state == "idle" then "pid #{pid} is idle; its query already finished"
                   else "pid #{pid} runs another query now (query_start #{queried}, not #{query_start})"
                   end
          "nothing done: #{reason}"
        end
      end
    end
  end
end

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
      # query, explain, tables and describe_table. Every one runs in Database#read: a READ
      # ONLY transaction, always rolled back, as the read binding's per-run user.
      class Reads
        extend T::Sig

        DEFAULT_ROWS = 100
        MAX_ROWS = 1000
        # How far past the row cap `query` counts before saying "at least".
        COUNT_LIMIT = 10_000
        DEFAULT_TABLES = 200
        MAX_TABLES = 1000
        CURSOR = "fleet_query"
        KINDS = "CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned table' WHEN 'v' THEN 'view' " \
                "WHEN 'm' THEN 'materialized view' WHEN 'f' THEN 'foreign table' ELSE c.relkind::text END"
        APPROX_ROWS = "CASE WHEN c.reltuples < 0 THEN NULL ELSE c.reltuples::bigint END"
        TABLES_SQL = T.let(<<~SQL.freeze, String)
          SELECT n.nspname AS schema, c.relname AS name, #{KINDS} AS kind, #{APPROX_ROWS} AS approx_rows,
                 pg_size_pretty(pg_total_relation_size(c.oid)) AS size, count(*) OVER () AS total
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND NOT c.relispartition
            AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg\\_%'
            AND ($1::text[] IS NULL OR n.nspname = ANY ($1::text[]))
            AND ($2::text IS NULL OR c.relname ILIKE $2)
          ORDER BY 1, 2 LIMIT $3
        SQL
        TABLE_SQL = T.let(<<~SQL.freeze, String)
          SELECT n.nspname, c.relname, #{KINDS} AS kind, #{APPROX_ROWS} AS approx_rows,
                 pg_size_pretty(pg_total_relation_size(c.oid)) AS size, obj_description(c.oid, 'pg_class') AS comment,
                 c.oid::text
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = to_regclass($1)
        SQL
        COLUMNS_SQL = <<~SQL
          SELECT a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull, pg_get_expr(d.adbin, d.adrelid),
                 a.attidentity, a.attgenerated
          FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = $1::oid AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum
        SQL
        INDEXES_SQL = <<~SQL
          SELECT i.relname, pg_get_indexdef(x.indexrelid), x.indisvalid
          FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid WHERE x.indrelid = $1::oid ORDER BY i.relname
        SQL
        CONSTRAINTS_SQL = <<~SQL
          SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = $1::oid ORDER BY contype, conname
        SQL

        sig { params(database: Database, scope: Scope).void }
        def initialize(database:, scope:)
          @database = database
          @scope = scope
        end

        # One read-only statement. SELECT, WITH, VALUES and TABLE run through a cursor, so at
        # most max_rows come back and the rest are counted; SHOW runs as it is.
        sig { returns(String) }
        def query
          sql = statement
          keyword = Sql.keyword(sql)
          unless Sql::CURSOR.include?(keyword) || Sql::DIRECT.include?(keyword)
            raise Error, "#{@scope.label} runs one read-only SELECT, WITH, VALUES, TABLE or SHOW statement, " \
                         "not #{keyword}#{'; use explain for a plan' if keyword == 'EXPLAIN'}"
          end

          @database.read(@scope) do |conn|
            next whole(conn.exec_params(sql, [])) if Sql::DIRECT.include?(keyword)

            conn.exec_params("DECLARE #{CURSOR} NO SCROLL CURSOR FOR #{sql}", [])
            rows = conn.exec("FETCH FORWARD #{limit('max_rows', DEFAULT_ROWS, MAX_ROWS)} FROM #{CURSOR}")
            moved = conn.exec("MOVE FORWARD #{COUNT_LIMIT} IN #{CURSOR}").cmd_tuples
            more = if moved.zero? then nil
                   elsif moved == COUNT_LIMIT then "at least #{COUNT_LIMIT}"
                   else moved.to_s
                   end
            Shape.table(rows.fields, rows.values, more: more)
          end
        end

        # The plan of one statement, without running it: EXPLAIN (FORMAT TEXT), never ANALYZE.
        sig { returns(String) }
        def explain
          sql = statement
          keyword = Sql.keyword(sql)
          if %w[EXPLAIN ANALYZE].include?(keyword)
            raise Error, "#{@scope.label} never runs ANALYZE (it would execute the statement): pass the statement " \
                         "alone, without EXPLAIN"
          end

          options = @scope.args["verbose"] == true ? "FORMAT TEXT, VERBOSE" : "FORMAT TEXT"
          @database.read(@scope) do |conn|
            conn.exec_params("EXPLAIN (#{options}) #{sql}", []).values.map(&:first).join("\n")
          end
        end

        sig { returns(String) }
        def tables
          wanted = @scope.args["schema"]&.then { |s| [@scope.schema!(s.to_s)] } || @scope.schemas
          pattern = @scope.args["name_like"]&.to_s
          max = limit("limit", DEFAULT_TABLES, MAX_TABLES)
          @database.read(@scope) do |conn|
            result = conn.exec_params(TABLES_SQL, [wanted && PG::TextEncoder::Array.new.encode(wanted), pattern, max])
            rows = result.values
            Shape.table(result.fields[0..4].to_a, rows.map { |r| r[0..4].to_a }, more: rest(rows))
          end
        end

        sig { returns(String) }
        def describe_table
          name = @scope.args["table"].to_s
          raise Error, "#{@scope.label}: table is required" if name.empty?

          schema = @scope.args["schema"]&.to_s
          @database.read(@scope) do |conn|
            regclass = schema.nil? ? name : "#{PG::Connection.quote_ident(@scope.schema!(schema))}.#{quoted(name)}"
            head = conn.exec_params(TABLE_SQL, [regclass]).values.first
            raise Error, "#{@scope.label}: no table #{regclass} (visible to this credential)" if head.nil?

            @scope.schema!(head[0].to_s)
            describe(conn, head)
          end
        end

        private

        sig { returns(String) }
        def statement
          sql = @scope.args["sql"].to_s
          raise Error, "#{@scope.label}: sql is required" if Sql.keyword(sql).nil?

          sql
        end

        sig { params(name: String, default: Integer, max: Integer).returns(Integer) }
        def limit(name, default, max)
          value = @scope.args[name]
          value.nil? ? default : Integer(value).clamp(1, max)
        end

        # How many tables a listing left out, from its rows' window count (`total`).
        sig { params(rows: T::Array[T::Array[T.nilable(String)]]).returns(T.nilable(String)) }
        def rest(rows)
          total = rows.empty? ? 0 : Integer(T.must(rows.first).last, 10)
          total > rows.size ? (total - rows.size).to_s : nil
        end

        # A small result (SHOW), capped like any other.
        sig { params(result: PG::Result).returns(String) }
        def whole(result)
          rows = result.values
          max = limit("max_rows", DEFAULT_ROWS, MAX_ROWS)
          Shape.table(result.fields, rows.first(max), more: rows.size > max ? (rows.size - max).to_s : nil)
        end

        # A table name as given when it is already quoted or qualified, else quoted.
        sig { params(name: String).returns(String) }
        def quoted(name)
          name.start_with?('"') ? name : PG::Connection.quote_ident(name)
        end

        sig { params(conn: PG::Connection, head: T::Array[T.nilable(String)]).returns(String) }
        def describe(conn, head)
          schema, table, kind, approx, size, comment, oid = head
          rows = approx.nil? ? "row count unknown (never analyzed)" : "~#{approx} rows"
          lines = ["#{schema}.#{table} (#{kind}, #{rows}, #{size})"]
          lines << "comment: #{Shape.cell(comment)}" unless comment.nil?
          lines << "columns:"
          columns = conn.exec_params(COLUMNS_SQL, [oid]).values
          columns.each { |column| lines << "  #{column_line(column)}" }
          indexes = conn.exec_params(INDEXES_SQL, [oid]).values
          section(lines, "indexes", indexes.map { |n, d, valid| "#{n}: #{d}#{' (INVALID)' if valid == 'f'}" })
          section(lines, "constraints", conn.exec_params(CONSTRAINTS_SQL, [oid]).values.map { |n, d| "#{n}: #{d}" })
          lines.join("\n")
        end

        sig { params(lines: T::Array[String], title: String, items: T::Array[String]).void }
        def section(lines, title, items)
          return if items.empty?

          lines << "#{title}:"
          items.each { |item| lines << "  #{item}" }
        end

        sig { params(column: T::Array[T.nilable(String)]).returns(String) }
        def column_line(column)
          name, type, not_null, default, identity, generated = column
          parts = [name.to_s, type.to_s]
          parts << "not null" if not_null == "t"
          parts << "identity" unless identity.to_s.empty?
          if generated.to_s.empty?
            parts << "default #{default}" unless default.nil?
          else
            parts << "generated as #{default}"
          end
          parts.join("  ")
        end
      end
    end
  end
end

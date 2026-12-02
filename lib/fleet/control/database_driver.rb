# typed: strict
# frozen_string_literal: true

require "uri"
require "pg"
require "sorbet-runtime"
require "fleet/schema/database_trigger"

module Fleet
  module Control
    # Runs a database trigger's query for the poller (design §7.4). The query is wrapped so
    # the platform, not the author, sets the row limit and the order: rows come back sorted
    # by the cursor column, which is what lets the poller advance past an accepted prefix.
    # Every value is returned as text (or nil), exactly as the server rendered it.
    class DatabaseDriver
      extend T::Sig
      extend T::Helpers

      abstract!

      Row = T.type_alias { T::Hash[String, T.nilable(String)] }

      class Error < StandardError; end

      class Query < T::Struct
        const :target, String
        const :username, String
        const :password, String
        const :sql, String
        const :cursor, T.nilable(String)
        const :column, String
        const :limit, Integer
        const :timeout_ms, Integer

        extend T::Sig

        sig { returns(String) }
        def inspect
          "#<Fleet::Control::DatabaseDriver::Query target=#{target} username=#{username} password=[REDACTED]>"
        end
        alias to_s inspect
      end

      sig { abstract.params(query: Query).returns(T::Array[Row]) }
      def rows(query); end

      # Postgres through the `pg` gem: one connection per tick, a READ ONLY transaction with
      # a local statement timeout, never committed.
      class Postgres < DatabaseDriver
        Connector = T.type_alias { T.proc.params(params: T::Hash[Symbol, T.untyped]).returns(PG::Connection) }

        CONNECT_TIMEOUT_SECONDS = 10

        sig { params(connect: Connector).void }
        def initialize(connect: ->(params) { PG.connect(**params) })
          super()
          @connect = connect
        end

        sig { override.params(query: Query).returns(T::Array[Row]) }
        def rows(query)
          conn = @connect.call(params(query))
          begin
            conn.exec("BEGIN READ ONLY")
            conn.exec("SET LOCAL statement_timeout = #{Integer(query.timeout_ms)}")
            conn.exec_params(self.class.wrap(query), [query.cursor]).to_a
          ensure
            conn.close # closing aborts the transaction; nothing is ever committed
          end
        rescue PG::Error => e
          # The server message may quote row data; the error class (one per SQLSTATE) is enough.
          raise Error, "postgres query failed: #{e.class.name}"
        end

        # The author's query as a subquery, with :cursor bound to $1. The newline keeps a
        # trailing `--` comment from swallowing the wrapper.
        sig { params(query: Query).returns(String) }
        def self.wrap(query)
          inner = query.sql.strip.delete_suffix(";").rstrip.gsub(Schema::DatabaseTrigger::CURSOR_PLACEHOLDER, "$1")
          "SELECT * FROM (#{inner}\n) AS fleet_poll ORDER BY #{PG::Connection.quote_ident(query.column)} " \
            "LIMIT #{Integer(query.limit)}"
        end

        private

        sig { params(query: Query).returns(T::Hash[Symbol, T.untyped]) }
        def params(query)
          uri = URI.parse(query.target)
          options = URI.decode_www_form(uri.query.to_s).to_h.transform_keys(&:to_sym)
          options.merge(host: uri.host, port: uri.port || 5432, dbname: uri.path.to_s.delete_prefix("/"),
                        user: query.username, password: query.password,
                        connect_timeout: CONNECT_TIMEOUT_SECONDS, application_name: "fleet-poller")
        end
      end
    end
  end
end

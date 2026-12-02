# typed: strict
# frozen_string_literal: true

require "uri"
require "pg"
require "sorbet-runtime"
require "fleet/mcp/postgres/scope"

module Fleet
  module MCP
    module Postgres
      # How the service reaches a customer database: one connection per call, as the run's
      # leased per-run user, to the credential's target, closed when the call ends. Every
      # session has connect_timeout, statement_timeout, lock_timeout,
      # idle_in_transaction_session_timeout and TimeZone=UTC set, and application_name
      # `fleet/<run>/<tool>`; sslmode and the other libpq options come from the target's query
      # string. The target's host must be in the platform's allowlist (FLEET_PG_HOSTS), so a
      # leased password is only ever sent to a database host the platform team listed.
      class Database
        extend T::Sig

        Connect = T.type_alias { T.proc.params(params: T::Hash[Symbol, T.untyped]).returns(PG::Connection) }

        # Deployment settings (deploy/platform/README.md).
        class Settings < T::Struct
          extend T::Sig

          # host or host:port entries; a host may start with `*.` for any subdomain.
          const :hosts, T::Array[String]
          const :connect_timeout_s, Integer, default: 10
          const :statement_timeout_ms, Integer, default: 30_000
          const :lock_timeout_ms, Integer, default: 5_000
          const :idle_timeout_ms, Integer, default: 60_000
          const :max_bytes, Integer, default: 32_768

          sig { params(host: String, port: Integer).returns(T::Boolean) }
          def host_allowed?(host, port)
            hosts.any? do |entry|
              name, allowed_port = entry.split(":", 2)
              name = name.to_s.downcase
              matches = name.start_with?("*.") ? host.downcase.end_with?(name[1..].to_s) : host.downcase == name
              matches && (allowed_port.nil? || Integer(allowed_port, 10) == port)
            end
          end
        end

        # Longest statement timeout a call may ask for (`timeout_seconds`).
        MAX_TIMEOUT_MS = 120_000
        OWN = %i[host port dbname user password connect_timeout application_name].freeze

        sig { returns(Settings) }
        attr_reader :settings

        sig { params(settings: Settings, connect: Connect).void }
        def initialize(settings:, connect: ->(params) { PG.connect(**params) })
          @settings = settings
          @connect = connect
        end

        # A session as the call's credential (`risk` picks the binding, as Scope#credential),
        # closed afterwards: closing aborts any transaction still open.
        sig do
          type_parameters(:R)
            .params(scope: Scope, risk: T.nilable(String),
                    block: T.proc.params(conn: PG::Connection).returns(T.type_parameter(:R)))
            .returns(T.type_parameter(:R))
        end
        def session(scope, risk: nil, &block)
          credential = scope.credential(risk: risk)
          conn = @connect.call(params(scope, credential))
          begin
            block.call(conn)
          ensure
            conn.close
          end
        end

        # A READ ONLY transaction that is always rolled back, with the call's statement
        # timeout and search_path.
        sig do
          type_parameters(:R)
            .params(scope: Scope, block: T.proc.params(conn: PG::Connection).returns(T.type_parameter(:R)))
            .returns(T.type_parameter(:R))
        end
        def read(scope, &block)
          session(scope) do |conn|
            begin_transaction(conn, scope, "BEGIN READ ONLY")
            result = block.call(conn)
            conn.exec("ROLLBACK")
            result
          end
        end

        # A read-write transaction with the call's statement timeout and search_path,
        # committed when the block returns, as the write binding's credential.
        sig do
          type_parameters(:R)
            .params(scope: Scope, block: T.proc.params(conn: PG::Connection).returns(T.type_parameter(:R)))
            .returns(T.type_parameter(:R))
        end
        def write(scope, &block)
          session(scope) do |conn|
            begin_transaction(conn, scope, "BEGIN")
            result = block.call(conn)
            conn.exec("COMMIT")
            result
          end
        end

        # The call's statement timeout: its `timeout_seconds`, up to MAX_TIMEOUT_MS, or the
        # platform default.
        sig { params(scope: Scope).returns(Integer) }
        def timeout_ms(scope)
          asked = scope.args["timeout_seconds"]
          return @settings.statement_timeout_ms if asked.nil?

          (Integer(asked) * 1000).clamp(1000, MAX_TIMEOUT_MS)
        end

        # A Postgres error as the model reads it: the server's primary message and SQLSTATE.
        # One statement per call is the server's own rule; its refusal is worded for the model.
        sig { params(scope: Scope, error: PG::Error).returns(String) }
        def self.message(scope, error)
          result = error.result
          primary = result&.error_field(PG::Constants::PG_DIAG_MESSAGE_PRIMARY)
          state = result&.error_field(PG::Constants::PG_DIAG_SQLSTATE)
          if primary.to_s.include?("cannot insert multiple commands")
            return "#{scope.label}: one statement per call; multiple statements are refused"
          end

          text = primary || error.message.to_s.sub(/\AERROR:\s+/, "").lines.first.to_s.strip
          "#{scope.label}: #{text}#{" (SQLSTATE #{state})" if state}"
        end

        private

        sig { params(conn: PG::Connection, scope: Scope, statement: String).void }
        def begin_transaction(conn, scope, statement)
          conn.exec(statement)
          conn.exec("SET LOCAL statement_timeout = #{timeout_ms(scope)}")
          path = scope.search_path
          return if path.nil? || path.empty?

          conn.exec("SET LOCAL search_path = #{path.map { |s| PG::Connection.quote_ident(s) }.join(', ')}")
        end

        sig { params(scope: Scope, credential: Credential).returns(T::Hash[Symbol, T.untyped]) }
        def params(scope, credential)
          uri = URI.parse(credential.target)
          host = uri.host.to_s
          port = uri.port || 5432
          unless @settings.host_allowed?(host, port)
            raise RunContext::Refused, "#{scope.label}: target host #{host}:#{port} is not one the platform allows " \
                                       "(FLEET_PG_HOSTS)"
          end

          options = URI.decode_www_form(uri.query.to_s).to_h.transform_keys(&:to_sym)
          OWN.each { |key| options.delete(key) }
          lease = credential.lease
          options.merge(host: host, port: port, dbname: uri.path.to_s.delete_prefix("/"),
                        user: lease.fields.fetch("username"), password: lease.fields.fetch("password"),
                        connect_timeout: @settings.connect_timeout_s, application_name: scope.application_name,
                        options: session_options(options[:options]))
        end

        sig { params(theirs: T.nilable(String)).returns(String) }
        def session_options(theirs)
          ours = "-c statement_timeout=#{@settings.statement_timeout_ms} " \
                 "-c lock_timeout=#{@settings.lock_timeout_ms} " \
                 "-c idle_in_transaction_session_timeout=#{@settings.idle_timeout_ms} -c TimeZone=UTC"
          theirs.nil? || theirs.empty? ? ours : "#{theirs} #{ours}"
        end
      end
    end
  end
end

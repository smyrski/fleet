# typed: false
# frozen_string_literal: true

require "pg"
require "rspec/mocks"

# A PG::Connection double for the postgres tool service's specs. Each statement (exec or
# exec_params) is answered by the first route whose pattern matches its SQL: a result hash
# ({fields:, values:, cmd_status:, cmd_tuples:}), an exception to raise, or a lambda of the
# params returning either. Anything unrouted (BEGIN, SET LOCAL, ROLLBACK, COMMIT) answers an
# empty result. `pg_statements` lists [sql, params] in order, `pg_sql` just the SQL.
module FakePg
  include RSpec::Mocks::ExampleMethods

  def fake_pg(routes = [], server_version: 170_006)
    statements = []
    conn = instance_double(PG::Connection, close: nil, server_version: server_version)
    answer = lambda do |sql, params|
      statements << [sql, params]
      route = routes.find { |pattern, _| pattern.match?(sql) }
      response = route&.last
      response = response.call(params) if response.respond_to?(:call)
      raise response if response.is_a?(Exception)

      pg_result(**(response || {}))
    end
    allow(conn).to receive(:exec) { |sql| answer.call(sql, nil) }
    allow(conn).to receive(:exec_params) { |sql, params| answer.call(sql, params) }
    @pg_statements = statements
    conn
  end

  # The SQL of every statement the last fake connection was sent.
  def pg_sql = @pg_statements.map(&:first)
  def pg_statements = @pg_statements

  # The params of the last statement whose SQL matches `pattern`.
  def pg_params(pattern) = @pg_statements.reverse.find { |sql, _| pattern.match?(sql) }&.last

  def pg_result(fields: [], values: [], cmd_status: "SELECT #{values.size}", cmd_tuples: values.size)
    instance_double(PG::Result, fields: fields, values: values, ntuples: values.size, nfields: fields.size,
                                cmd_status: cmd_status, cmd_tuples: cmd_tuples).tap do |result|
      allow(result).to receive(:getvalue) { |row, col| values.fetch(row).fetch(col) }
    end
  end

  # A server error as libpq reports it, with its primary message and SQLSTATE.
  def pg_error(klass, primary, state)
    fields = { PG::Constants::PG_DIAG_MESSAGE_PRIMARY => primary, PG::Constants::PG_DIAG_SQLSTATE => state }
    result = instance_double(PG::Result)
    allow(result).to receive(:error_field) { |field| fields[field] }
    klass.new("ERROR:  #{primary}\n", result: result)
  end
end

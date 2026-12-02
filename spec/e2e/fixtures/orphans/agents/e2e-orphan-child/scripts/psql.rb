# typed: strict
# frozen_string_literal: true

require "pg"
require "fleet/sdk"

# Exposed as `scripts__psql`: runs one statement as the database user the sandbox leased for
# the call (libpq reads the PG* variables alone) and reports that user and the command status.
class Psql < Fleet::Tool
  extend T::Sig

  description "Run one SQL statement as the leased read-only user and report who ran it."
  credentials ["pg-ro"]

  sig { params(sql: String).returns(T::Hash[Symbol, T.untyped]) }
  def call(sql:)
    conn = PG.connect
    { user: conn.exec("SELECT current_user").getvalue(0, 0), cmd: conn.exec(sql).cmd_status }
  rescue PG::Error => e
    { error: e.message.lines.first.to_s.strip }
  end
end

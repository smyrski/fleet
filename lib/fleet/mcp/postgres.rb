# typed: strict
# frozen_string_literal: true

require "fleet/mcp/postgres/server"

module Fleet
  module MCP
    # The `postgres` platform tool service (ADR-0011 §2, design §9.2): reads, monitoring and a
    # few approved changes on a customer Postgres, as the run's per-run database user from
    # Vault's database engine (design §10). Files:
    #
    #   postgres/server.rb    MCP tools from the catalog entry; per-call dispatch; output cap
    #   postgres/scope.rb     the call against the run's plan: pins (target, schema), lease
    #   postgres/database.rb  one connection per call: timeouts, application_name, host
    #                         allowlist, READ ONLY (always rolled back) and write transactions
    #   postgres/sql.rb       the leading keyword, for cheap refusals (never the guarantee)
    #   postgres/shape.rb     rows as COPY-style text, cell and byte caps
    #   postgres/reads.rb     query, explain, tables, describe_table
    #   postgres/monitor.rb   activity, locks, slow_queries, replication
    #   postgres/lock_tree.rb the blocking tree `locks` prints
    #   postgres/writes.rb    cancel_backend, terminate_backend, execute
    module Postgres
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "fleet/registry/active_record_store/rows"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # Run-tree queries over `runs.parent_run_id` (design §12): a run's children, and the
      # ledger total of a run's whole subtree, summed by the database in one statement.
      module Lineage
        extend T::Sig

        # The run's ids and its descendants' (UNION, not UNION ALL, so a malformed cycle
        # still terminates), then SUM(bigint) over their cost rows and any row naming the run
        # as root. Postgres widens a bigint sum to numeric, never to a float.
        SUBTREE_SPEND_SQL = <<~SQL
          WITH RECURSIVE subtree(run_id) AS (
            SELECT CAST(:run_id AS varchar)
            UNION
            SELECT runs.run_id FROM runs JOIN subtree ON runs.parent_run_id = subtree.run_id
          )
          SELECT COALESCE(SUM(cost_usd_micros), 0) FROM costs
          WHERE run_id IN (SELECT run_id FROM subtree) OR root_run_id = :run_id
        SQL

        sig { params(run_id: String).returns(Integer) }
        def self.subtree_spend(run_id)
          sql = ActiveRecord::Base.sanitize_sql_array([SUBTREE_SPEND_SQL, { run_id: run_id }])
          # Borrow a connection for this query only: `.connection` would lease one to the
          # worker thread for good and drain the pool across activity threads.
          Integer(ActiveRecord::Base.with_connection { |connection| connection.select_value(sql) })
        end

        sig { params(run_id: String).returns(T::Array[RunRecord]) }
        def self.children(run_id)
          ::Registry::Run.where(parent_run_id: run_id).order(:started_at, :run_id).map { |row| Rows.run(row.attributes) }
        end
      end
    end
  end
end

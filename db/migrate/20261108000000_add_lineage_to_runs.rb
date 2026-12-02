# typed: false
# frozen_string_literal: true

# A subagent's parent and depth as columns (design §12), so the registry can list a run's
# children and sum a run's subtree in the ledger with one recursive query. The run's
# `lineage` JSON stays the record's source; rows written before this have no parent.
class AddLineageToRuns < ActiveRecord::Migration[8.1]
  def change
    change_table :runs, bulk: true do |t|
      t.string :parent_run_id
      t.integer :depth, default: 0, null: false
      t.index :parent_run_id
    end
  end
end

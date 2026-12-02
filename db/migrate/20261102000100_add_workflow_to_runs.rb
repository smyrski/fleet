# typed: false
# frozen_string_literal: true

# The Temporal workflow a run executes in, and the namespace it lives in (design §8.7).
# Whoever creates the run records them (the gateway at admission, `fleet test`, `fleet
# run --local`), so the reaper can ask Temporal about a pending run without the gateway's
# `trigger_accepted` audit. Rows written before this migration have neither.
class AddWorkflowToRuns < ActiveRecord::Migration[8.1]
  def change
    change_table :runs, bulk: true do |t|
      t.string :workflow_id
      t.string :workflow_namespace
    end
  end
end

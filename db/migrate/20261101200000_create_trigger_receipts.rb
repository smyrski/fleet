# typed: false
# frozen_string_literal: true

# Trigger-event receipts (design §7.3 step 4, §8.8a): the run each trigger event started,
# keyed by event id, so a re-sent event (a database poller tick that crashed before saving
# its cursor) cannot start a second run after the first one finished. `claimed_at_ms` is
# epoch milliseconds; receipts older than the gateway's dedupe window are replaced.
class CreateTriggerReceipts < ActiveRecord::Migration[8.1]
  def change
    create_table :trigger_receipts, id: false do |t|
      t.string :event_id, null: false, primary_key: true
      t.string :team, null: false
      t.string :name, null: false
      t.string :run_id, null: false
      t.bigint :claimed_at_ms, null: false
      t.index :claimed_at_ms
    end
  end
end

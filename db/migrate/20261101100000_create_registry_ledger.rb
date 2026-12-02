# typed: false
# frozen_string_literal: true

# Admission state shared by every gateway and control replica (design §8.8a, §13):
# quota reservations, lock rows for per-key decisions, database-poller cursors, and
# per-source rate-limit buckets. Timestamps are ISO8601 strings like the rest of the
# registry; bucket times are epoch milliseconds so the limiter never touches a Float.
class CreateRegistryLedger < ActiveRecord::Migration[8.1]
  def change
    create_table :quota_entries, id: false do |t|
      t.string :run_id, null: false, primary_key: true
      t.string :team, null: false
      t.string :name, null: false
      t.float :amount_usd, null: false
      t.boolean :settled, null: false, default: false
      t.string :created_at, null: false
      t.index %i[team name created_at]
      t.index %i[team name settled]
    end

    create_table :counters, id: false do |t|
      t.string :key, null: false, primary_key: true
      t.integer :value, null: false, default: 0
    end

    create_table :cursors, id: false do |t|
      t.string :key, null: false, primary_key: true
      t.text :value
      t.integer :version, null: false, default: 0
      t.string :last_fired_at
      t.string :updated_at, null: false
    end

    create_table :rate_limits, id: false do |t|
      t.string :key, null: false, primary_key: true
      t.integer :tokens, null: false
      t.integer :remainder, null: false, default: 0
      t.bigint :updated_at_ms, null: false
    end
  end
end

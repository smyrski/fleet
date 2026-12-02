# typed: false
# frozen_string_literal: true

# Chargeback (design §13 "Chargeback"). Closing a calendar month stamps every ledger row it
# bills with `costs.billed_period`, so a row is billed exactly once: a row that lands after
# its month closed is still unstamped and is billed by the next close as an adjustment.
# `chargeback_periods` holds one row per closed month (its primary key makes the close
# idempotent) and `chargeback_statements` one immutable snapshot per team and month, in id
# order for the push exporter's cursor.
class CreateChargeback < ActiveRecord::Migration[8.1]
  def change
    add_column :costs, :billed_period, :string
    add_index :costs, %i[billed_period created_at]

    # rubocop:disable Rails/CreateTableWithTimestamps -- rows carry their own ISO8601 times
    create_table :chargeback_periods, primary_key: "period", id: :string do |t|
      t.string :closed_at, null: false
      t.string :closed_by, null: false
      t.integer :statements, null: false, default: 0
      t.integer :rows, null: false, default: 0
      t.bigint :total_usd_micros, null: false, default: 0
      t.bigint :adjustments_usd_micros, null: false, default: 0
    end

    create_table :chargeback_statements do |t|
      t.string :period, null: false
      t.string :team, null: false
      t.integer :format_version, null: false
      t.bigint :total_usd_micros, null: false
      t.bigint :adjustments_usd_micros, null: false, default: 0
      t.bigint :unmapped_usd_micros, null: false, default: 0
      t.text :document, null: false
      t.string :digest, null: false
      t.string :closed_at, null: false
      t.index %i[period team], unique: true
    end
    # rubocop:enable Rails/CreateTableWithTimestamps
  end
end

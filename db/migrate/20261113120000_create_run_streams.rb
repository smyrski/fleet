# typed: false
# frozen_string_literal: true

# The live investigation view (design §17): an append-only event log per run that the run
# page's SSE endpoint replays by seq, the per-run head that hands seqs out in commit order,
# and the versioned findings report_findings writes (design §9.5). Stream rows are pruned
# by the reaper some time after their run finishes; findings stay.
class CreateRunStreams < ActiveRecord::Migration[8.1]
  def change
    # rubocop:disable Rails/CreateTableWithTimestamps -- rows carry their own integer ms / ISO8601 times
    create_table :run_stream_events do |t|
      t.string :run_id, null: false
      t.bigint :seq, null: false
      t.string :kind, null: false
      t.string :attempt
      t.string :dedupe_key
      t.text :payload, null: false, default: "{}"
      t.bigint :created_at_ms, null: false
      t.index %i[run_id seq], unique: true
      t.index %i[run_id dedupe_key], unique: true, where: "dedupe_key IS NOT NULL"
    end

    create_table :run_stream_heads, primary_key: "run_id", id: :string do |t|
      t.bigint :last_seq, null: false, default: 0
    end

    create_table :run_findings do |t|
      t.string :run_id, null: false
      t.integer :version, null: false
      t.string :idempotency_key, null: false
      t.text :findings, null: false
      t.integer :turn, null: false, default: 0
      t.string :tool_call_id
      t.string :created_at, null: false
      t.index %i[run_id version], unique: true
      t.index :idempotency_key, unique: true
    end
    # rubocop:enable Rails/CreateTableWithTimestamps
  end
end

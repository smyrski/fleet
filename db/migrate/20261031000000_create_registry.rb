# typed: false
# frozen_string_literal: true

# Initial registry schema (design §4, §13, §16). Structured contract fields are JSON text;
# everything the gateway, ledger, and UI filter on is a real indexed column. Timestamps are
# ISO8601 strings so rows compare and serialize identically to the in-memory store.
# Registry rows carry their own ISO8601 `created_at` strings and have natural primary
# keys, so Rails timestamps are deliberately absent; one migration defines the whole
# initial schema.
class CreateRegistry < ActiveRecord::Migration[8.1]
  def change # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
    # rubocop:disable Rails/CreateTableWithTimestamps
    create_table :agent_versions do |t|
      t.string :team, null: false
      t.string :name, null: false
      t.string :bundle_hash, null: false
      t.string :bundle_uri, null: false
      t.string :commit_sha
      t.text :plan, null: false
      t.boolean :active, null: false, default: true
      t.string :created_at, null: false
      t.index %i[team name bundle_hash], unique: true
      t.index %i[team name active]
    end

    create_table :trigger_events, id: false do |t|
      t.string :event_id, null: false, primary_key: true
      t.string :team, null: false
      t.string :name, null: false
      t.string :source, null: false
      t.string :dedupe_key, null: false
      t.string :received_at, null: false
      t.text :event, null: false
      t.boolean :accepted, null: false, default: false
      t.string :run_id
      t.text :reason, null: false, default: ""
      t.index %i[team name received_at]
      t.index :dedupe_key
      t.index :run_id
    end

    create_table :runs, id: false do |t|
      t.string :run_id, null: false, primary_key: true
      t.string :team, null: false
      t.string :name, null: false
      t.string :bundle_hash, null: false
      t.string :trigger_id, null: false
      t.string :root_run_id, null: false
      t.text :lineage, null: false
      t.string :status, null: false
      t.string :started_at, null: false
      t.string :finished_at
      t.text :outcome
      t.integer :turns, null: false, default: 0
      t.integer :tool_calls, null: false, default: 0
      t.float :spend_usd, null: false, default: 0.0
      t.integer :epoch, null: false, default: 0
      t.index %i[team name status]
      t.index :root_run_id
      t.index :started_at
    end

    create_table :messages, id: :string do |t|
      t.string :run_id, null: false
      t.integer :epoch, null: false
      t.integer :seq, null: false
      t.string :role, null: false
      t.text :content, null: false, default: ""
      t.text :tool_calls, null: false, default: "[]"
      t.string :tool_call_id
      t.string :content_ref
      t.string :created_at, null: false
      t.index %i[run_id epoch seq]
    end

    create_table :tool_calls, id: false do |t|
      t.string :idempotency_key, null: false, primary_key: true
      t.string :run_id, null: false
      t.integer :turn, null: false
      t.text :call, null: false
      t.string :status, null: false
      t.string :result_status
      t.text :decision
      t.integer :duration_ms, null: false, default: 0
      t.string :result_sha256
      t.text :credentials_used, null: false, default: "[]"
      t.string :created_at, null: false
      t.index %i[run_id turn]
    end

    create_table :costs do |t|
      t.string :run_id, null: false
      t.integer :turn, null: false
      t.string :model, null: false
      t.string :team, null: false
      t.string :name, null: false
      t.string :root_run_id, null: false
      t.string :provider, null: false
      t.text :usage, null: false
      t.float :cost_usd, null: false
      t.integer :latency_ms, null: false, default: 0
      t.string :trigger_source, null: false, default: ""
      t.string :created_at, null: false
      t.index %i[run_id turn model], unique: true
      t.index %i[team name created_at]
      t.index :root_run_id
    end

    create_table :approvals, id: false do |t|
      t.string :request_id, null: false, primary_key: true
      t.string :run_id, null: false
      t.text :request, null: false
      t.text :decision
      t.string :created_at, null: false
      t.index :run_id
    end

    create_table :audit_events do |t|
      t.string :run_id
      t.string :kind, null: false
      t.string :actor, null: false, default: "platform"
      t.text :detail, null: false, default: "{}"
      t.string :created_at, null: false
      t.index %i[run_id created_at]
      t.index :kind
    end

    create_table :blobs, id: false do |t|
      t.string :ref, null: false, primary_key: true
      t.string :content_type, null: false
      t.binary :bytes, null: false
    end
    # rubocop:enable Rails/CreateTableWithTimestamps
  end
end

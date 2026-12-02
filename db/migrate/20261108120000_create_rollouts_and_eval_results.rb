# typed: false
# frozen_string_literal: true

# Canary rollouts and replay-eval results (design §6 "Rollout", §15 "Replay evals").
# `rollouts` holds one row per canary of an agent; the partial unique index allows at most
# one `active` rollout per agent, so two deploys racing cannot both start one.
# `eval_results` holds one row per case of one eval run (`fleet eval`) against a bundle.
class CreateRolloutsAndEvalResults < ActiveRecord::Migration[8.1]
  def change # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
    # rubocop:disable Rails/CreateTableWithTimestamps -- rows carry their own ISO8601 times
    create_table :rollouts, id: :string do |t|
      t.string :team, null: false
      t.string :name, null: false
      t.string :stable_bundle_hash, null: false
      t.string :candidate_bundle_hash, null: false
      t.text :spec, null: false
      t.string :status, null: false
      t.string :started_at, null: false
      t.string :decided_at
      t.string :actor
      t.text :reason, null: false, default: ""
      t.index %i[team name started_at]
      t.index %i[team name], unique: true, where: "status = 'active'", name: "index_rollouts_one_active_per_agent"
    end

    create_table :eval_results do |t|
      t.string :eval_id, null: false
      t.string :team, null: false
      t.string :name, null: false
      t.string :bundle_hash, null: false
      t.string :case_name, null: false
      t.string :mode, null: false
      t.string :run_id
      t.string :source_run_id
      t.boolean :passed, null: false, default: false
      t.integer :score_bps
      t.string :status
      t.integer :turns, null: false, default: 0
      t.integer :tool_calls, null: false, default: 0
      t.bigint :cost_usd_micros, null: false, default: 0
      t.text :baseline, null: false, default: "{}"
      t.text :failures, null: false, default: "[]"
      t.text :judge, null: false, default: "[]"
      t.string :created_at, null: false
      t.index %i[eval_id case_name], unique: true
      t.index %i[team name bundle_hash]
    end
    # rubocop:enable Rails/CreateTableWithTimestamps

    # Per-version canary measures read an agent's runs on one bundle since a point in time.
    add_index :runs, %i[team name bundle_hash started_at]
  end
end

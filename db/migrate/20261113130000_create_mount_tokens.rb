# typed: false
# frozen_string_literal: true

# Run-scoped bearers for the platform tool service mounts (ADR-0011, design §10). Control
# mints one at sandbox start and keeps only its SHA-256 here, with the plan the sandbox was
# started with; teardown sets `revoked_at`. The mounts look a presented bearer up by digest.
class CreateMountTokens < ActiveRecord::Migration[8.1]
  def change
    create_table :mount_tokens, id: false do |t|
      t.string :digest, null: false, primary_key: true
      t.string :run_id, null: false
      t.text :plan, null: false
      t.string :created_at, null: false
      t.string :revoked_at
    end
    add_index :mount_tokens, :run_id
  end
end

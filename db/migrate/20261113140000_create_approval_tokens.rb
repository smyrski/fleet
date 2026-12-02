# typed: false
# frozen_string_literal: true

# Single-use approval tokens (ADR-0011, design §10 principle 4). Control issues one when a
# person grants a tool call's approval and keeps only its SHA-256, bound to the run, call id,
# tool and a digest of the arguments; the tool service consumes it with one conditional
# update (`consumed_at` still null), recording the consuming call's idempotency key and its
# result so a retry of the same attempt gets the same answer. One token per approval.
class CreateApprovalTokens < ActiveRecord::Migration[8.1]
  def change
    create_table :approval_tokens, id: false do |t|
      t.string :digest, null: false, primary_key: true
      t.string :approval_id, null: false
      t.string :run_id, null: false
      t.string :call_id, null: false
      t.string :tool, null: false
      t.string :args_digest, null: false
      t.string :issued_at, null: false
      t.string :expires_at, null: false
      t.string :consumed_at
      t.string :consumed_key
      t.text :result
      t.string :revoked_at
    end
    add_index :approval_tokens, :approval_id, unique: true
    add_index :approval_tokens, :run_id
  end
end

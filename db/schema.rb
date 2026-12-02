# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_11_13_140000) do
  create_table "agent_versions", force: :cascade do |t|
    t.string "team", null: false
    t.string "name", null: false
    t.string "bundle_hash", null: false
    t.string "bundle_uri", null: false
    t.string "commit_sha"
    t.text "plan", null: false
    t.boolean "active", default: true, null: false
    t.string "created_at", null: false
    t.text "triggers", default: "[]", null: false
    t.index ["team", "name", "active"], name: "index_agent_versions_on_team_and_name_and_active"
    t.index ["team", "name", "bundle_hash"], name: "index_agent_versions_on_team_and_name_and_bundle_hash", unique: true
  end

  create_table "approval_tokens", primary_key: "digest", id: :string, force: :cascade do |t|
    t.string "approval_id", null: false
    t.string "run_id", null: false
    t.string "call_id", null: false
    t.string "tool", null: false
    t.string "args_digest", null: false
    t.string "issued_at", null: false
    t.string "expires_at", null: false
    t.string "consumed_at"
    t.string "consumed_key"
    t.text "result"
    t.string "revoked_at"
    t.index ["approval_id"], name: "index_approval_tokens_on_approval_id", unique: true
    t.index ["run_id"], name: "index_approval_tokens_on_run_id"
  end

  create_table "approvals", primary_key: "request_id", id: :string, force: :cascade do |t|
    t.string "run_id", null: false
    t.text "request", null: false
    t.text "decision"
    t.string "created_at", null: false
    t.index ["run_id"], name: "index_approvals_on_run_id"
  end

  create_table "audit_events", force: :cascade do |t|
    t.string "run_id"
    t.string "kind", null: false
    t.string "actor", default: "platform", null: false
    t.text "detail", default: "{}", null: false
    t.string "created_at", null: false
    t.index ["kind"], name: "index_audit_events_on_kind"
    t.index ["run_id", "created_at"], name: "index_audit_events_on_run_id_and_created_at"
    t.index ["run_id"], name: "index_audit_events_one_slack_thread_per_run", unique: true, where: "kind = 'slack.thread'"
  end

  create_table "blobs", primary_key: "ref", id: :string, force: :cascade do |t|
    t.string "content_type", null: false
    t.binary "bytes", null: false
  end

  create_table "chargeback_periods", primary_key: "period", id: :string, force: :cascade do |t|
    t.string "closed_at", null: false
    t.string "closed_by", null: false
    t.integer "statements", default: 0, null: false
    t.integer "rows", default: 0, null: false
    t.bigint "total_usd_micros", default: 0, null: false
    t.bigint "adjustments_usd_micros", default: 0, null: false
  end

  create_table "chargeback_statements", force: :cascade do |t|
    t.string "period", null: false
    t.string "team", null: false
    t.integer "format_version", null: false
    t.bigint "total_usd_micros", null: false
    t.bigint "adjustments_usd_micros", default: 0, null: false
    t.bigint "unmapped_usd_micros", default: 0, null: false
    t.text "document", null: false
    t.string "digest", null: false
    t.string "closed_at", null: false
    t.index ["period", "team"], name: "index_chargeback_statements_on_period_and_team", unique: true
  end

  create_table "costs", force: :cascade do |t|
    t.string "run_id", null: false
    t.integer "turn", null: false
    t.string "model", null: false
    t.string "team", null: false
    t.string "name", null: false
    t.string "root_run_id", null: false
    t.string "provider", null: false
    t.text "usage", null: false
    t.integer "latency_ms", default: 0, null: false
    t.string "trigger_source", default: "", null: false
    t.string "created_at", null: false
    t.bigint "cost_usd_micros", null: false
    t.string "billed_period"
    t.index ["billed_period", "created_at"], name: "index_costs_on_billed_period_and_created_at"
    t.index ["root_run_id"], name: "index_costs_on_root_run_id"
    t.index ["run_id", "turn", "model"], name: "index_costs_on_run_id_and_turn_and_model", unique: true
    t.index ["team", "name", "created_at"], name: "index_costs_on_team_and_name_and_created_at"
  end

  create_table "counters", primary_key: "key", id: :string, force: :cascade do |t|
    t.integer "value", default: 0, null: false
  end

  create_table "cursors", primary_key: "key", id: :string, force: :cascade do |t|
    t.text "value"
    t.integer "version", default: 0, null: false
    t.string "last_fired_at"
    t.string "updated_at", null: false
  end

  create_table "eval_results", force: :cascade do |t|
    t.string "eval_id", null: false
    t.string "team", null: false
    t.string "name", null: false
    t.string "bundle_hash", null: false
    t.string "case_name", null: false
    t.string "mode", null: false
    t.string "run_id"
    t.string "source_run_id"
    t.boolean "passed", default: false, null: false
    t.integer "score_bps"
    t.string "status"
    t.integer "turns", default: 0, null: false
    t.integer "tool_calls", default: 0, null: false
    t.bigint "cost_usd_micros", default: 0, null: false
    t.text "baseline", default: "{}", null: false
    t.text "failures", default: "[]", null: false
    t.text "judge", default: "[]", null: false
    t.string "created_at", null: false
    t.index ["eval_id", "case_name"], name: "index_eval_results_on_eval_id_and_case_name", unique: true
    t.index ["team", "name", "bundle_hash"], name: "index_eval_results_on_team_and_name_and_bundle_hash"
  end

  create_table "messages", id: :string, force: :cascade do |t|
    t.string "run_id", null: false
    t.integer "epoch", null: false
    t.integer "seq", null: false
    t.string "role", null: false
    t.text "content", default: "", null: false
    t.text "tool_calls", default: "[]", null: false
    t.string "tool_call_id"
    t.string "content_ref"
    t.string "created_at", null: false
    t.index ["run_id", "epoch", "seq"], name: "index_messages_on_run_id_and_epoch_and_seq"
  end

  create_table "mount_tokens", primary_key: "digest", id: :string, force: :cascade do |t|
    t.string "run_id", null: false
    t.text "plan", null: false
    t.string "created_at", null: false
    t.string "revoked_at"
    t.index ["run_id"], name: "index_mount_tokens_on_run_id"
  end

  create_table "quota_entries", primary_key: "run_id", id: :string, force: :cascade do |t|
    t.string "team", null: false
    t.string "name", null: false
    t.boolean "settled", default: false, null: false
    t.string "created_at", null: false
    t.bigint "amount_usd_micros", null: false
    t.index ["created_at"], name: "index_quota_entries_on_created_at"
    t.index ["team", "created_at"], name: "index_quota_entries_on_team_and_created_at"
    t.index ["team", "name", "created_at"], name: "index_quota_entries_on_team_and_name_and_created_at"
    t.index ["team", "name", "settled"], name: "index_quota_entries_on_team_and_name_and_settled"
  end

  create_table "rate_limits", primary_key: "key", id: :string, force: :cascade do |t|
    t.integer "tokens", null: false
    t.integer "remainder", default: 0, null: false
    t.bigint "updated_at_ms", null: false
  end

  create_table "rollouts", id: :string, force: :cascade do |t|
    t.string "team", null: false
    t.string "name", null: false
    t.string "stable_bundle_hash", null: false
    t.string "candidate_bundle_hash", null: false
    t.text "spec", null: false
    t.string "status", null: false
    t.string "started_at", null: false
    t.string "decided_at"
    t.string "actor"
    t.text "reason", default: "", null: false
    t.index ["team", "name", "started_at"], name: "index_rollouts_on_team_and_name_and_started_at"
    t.index ["team", "name"], name: "index_rollouts_one_active_per_agent", unique: true, where: "status = 'active'"
  end

  create_table "run_findings", force: :cascade do |t|
    t.string "run_id", null: false
    t.integer "version", null: false
    t.string "idempotency_key", null: false
    t.text "findings", null: false
    t.integer "turn", default: 0, null: false
    t.string "tool_call_id"
    t.string "created_at", null: false
    t.index ["idempotency_key"], name: "index_run_findings_on_idempotency_key", unique: true
    t.index ["run_id", "version"], name: "index_run_findings_on_run_id_and_version", unique: true
  end

  create_table "run_stream_events", force: :cascade do |t|
    t.string "run_id", null: false
    t.bigint "seq", null: false
    t.string "kind", null: false
    t.string "attempt"
    t.string "dedupe_key"
    t.text "payload", default: "{}", null: false
    t.bigint "created_at_ms", null: false
    t.index ["run_id", "dedupe_key"], name: "index_run_stream_events_on_run_id_and_dedupe_key", unique: true, where: "dedupe_key IS NOT NULL"
    t.index ["run_id", "seq"], name: "index_run_stream_events_on_run_id_and_seq", unique: true
  end

  create_table "run_stream_heads", primary_key: "run_id", id: :string, force: :cascade do |t|
    t.bigint "last_seq", default: 0, null: false
  end

  create_table "runs", primary_key: "run_id", id: :string, force: :cascade do |t|
    t.string "team", null: false
    t.string "name", null: false
    t.string "bundle_hash", null: false
    t.string "trigger_id", null: false
    t.string "root_run_id", null: false
    t.text "lineage", null: false
    t.string "status", null: false
    t.string "started_at", null: false
    t.string "finished_at"
    t.text "outcome"
    t.integer "turns", default: 0, null: false
    t.integer "tool_calls", default: 0, null: false
    t.integer "epoch", default: 0, null: false
    t.string "workflow_id"
    t.string "workflow_namespace"
    t.bigint "spend_usd_micros", default: 0, null: false
    t.string "parent_run_id"
    t.integer "depth", default: 0, null: false
    t.index ["finished_at", "run_id"], name: "index_runs_on_finished_at_and_run_id"
    t.index ["parent_run_id"], name: "index_runs_on_parent_run_id"
    t.index ["root_run_id"], name: "index_runs_on_root_run_id"
    t.index ["started_at", "run_id"], name: "index_runs_active_on_started_at_and_run_id", where: "status IN ('pending', 'running', 'waiting_human', 'waiting_approval')"
    t.index ["started_at"], name: "index_runs_on_started_at"
    t.index ["team", "name", "bundle_hash", "started_at"], name: "index_runs_on_team_and_name_and_bundle_hash_and_started_at"
    t.index ["team", "name", "started_at", "run_id"], name: "index_runs_on_team_and_name_and_started_at_and_run_id"
    t.index ["team", "name", "status"], name: "index_runs_on_team_and_name_and_status"
  end

  create_table "tool_calls", primary_key: "idempotency_key", id: :string, force: :cascade do |t|
    t.string "run_id", null: false
    t.integer "turn", null: false
    t.text "call", null: false
    t.string "status", null: false
    t.string "result_status"
    t.text "decision"
    t.integer "duration_ms", default: 0, null: false
    t.string "result_sha256"
    t.text "credentials_used", default: "[]", null: false
    t.string "created_at", null: false
    t.string "approval_id"
    t.string "source"
    t.string "server"
    t.string "result_ref"
    t.index ["run_id", "turn"], name: "index_tool_calls_on_run_id_and_turn"
  end

  create_table "trigger_events", primary_key: "event_id", id: :string, force: :cascade do |t|
    t.string "team", null: false
    t.string "name", null: false
    t.string "source", null: false
    t.string "dedupe_key", null: false
    t.string "received_at", null: false
    t.text "event", null: false
    t.boolean "accepted", default: false, null: false
    t.string "run_id"
    t.text "reason", default: "", null: false
    t.index ["dedupe_key"], name: "index_trigger_events_on_dedupe_key"
    t.index ["run_id"], name: "index_trigger_events_on_run_id"
    t.index ["team", "name", "received_at"], name: "index_trigger_events_on_team_and_name_and_received_at"
  end

  create_table "trigger_receipts", primary_key: "event_id", id: :string, force: :cascade do |t|
    t.string "team", null: false
    t.string "name", null: false
    t.string "run_id", null: false
    t.bigint "claimed_at_ms", null: false
    t.bigint "consumed_at_ms"
    t.bigint "restarting_at_ms"
    t.index ["claimed_at_ms"], name: "index_trigger_receipts_on_claimed_at_ms"
  end
end

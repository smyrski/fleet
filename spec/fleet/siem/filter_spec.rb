# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/siem"

RSpec.describe Fleet::Siem::Filter do
  # An audit entry with id 7 (defaults: platform actor, run_1, a fixed second).
  let(:entry) do
    lambda do |kind, detail = {}, **fields|
      event = { run_id: "run_1", kind: kind, actor: "platform", detail: detail, created_at: "2026-11-08T12:00:01Z" }
      Fleet::Siem::Entry.new(id: 7, event: Fleet::Registry::AuditEvent.new(**event, **fields))
    end
  end

  let(:filter) { described_class.new }

  it "turns an approval decision into a record with integer ms time, category and outcome" do
    record = filter.record(entry.call("approval.decided", { "request_id" => "r", "approved" => false },
                                      actor: "user:U1"))
    expect(record).to eq("id" => 7, "source" => "fleet", "ts_ms" => 1_794_139_201_000, "kind" => "approval.decided",
                         "category" => "approval", "outcome" => "denied", "actor" => "user:U1", "run_id" => "run_1",
                         "detail" => { "request_id" => "r", "approved" => false })
    expect(filter.record(entry.call("approval_decided", { "approved" => true }))["outcome"]).to eq("approved")
  end

  it "sends tool calls only when a policy decided them, with arguments redacted" do
    decision = { "action" => "deny", "source" => "appa", "reason" => "untrusted" }
    denied = entry.call("tool_call", { "name" => "shell", "arguments" => { "command" => "rm -rf /" },
                                       "status" => "finished", "result_status" => "denied", "decision" => decision })
    record = filter.record(denied)
    expect(record).to include("category" => "policy", "outcome" => "denied")
    expect(record["detail"]).to include("arguments" => "[redacted]", "name" => "shell")
    expect(record["detail"]["decision"]).to eq("action" => "deny", "source" => "appa", "reason" => "[redacted]")
    waiting = entry.call("tool_call", { "status" => "awaiting_approval", "decision" => nil })
    expect(filter.record(waiting)).to include("category" => "policy", "outcome" => nil)
    approval_denied = entry.call("tool_call", { "status" => "denied", "result_status" => nil,
                                                "decision" => { "action" => "require_approval" } })
    expect(filter.record(approval_denied)).to include("category" => "policy", "outcome" => "denied")
    observed = entry.call("tool_call", { "result_status" => "ok", "decision" => { "action" => "observe" } })
    expect(filter.record(observed)["outcome"]).to eq("observe")
    expect(filter.record(entry.call("tool_call",
                                    { "result_status" => "ok", "decision" => { "action" => "allow" } }))).to be_nil
    expect(filter.record(entry.call("tool_call", { "status" => "started" }))).to be_nil
  end

  it "names credentials, hashes lease accessors and never passes a secret" do
    record = filter.record(entry.call("credential_issued", { "kind" => "vault_run_token", "accessor" => "acc-123",
                                                             "token" => "s.abc", "note" => "hvs.#{'x' * 24}" }))
    expect(record["outcome"]).to eq("issued")
    accessor = "sha256:#{Digest::SHA256.hexdigest('acc-123')[0, 16]}"
    expect(record["detail"]).to eq("kind" => "vault_run_token", "accessor" => accessor,
                                   "token" => "[redacted]", "note" => "[redacted]")
    expect(filter.record(entry.call("credential_revoked"))["outcome"]).to eq("revoked")
  end

  it "exports every reaper reconciliation by default" do
    { "reaper.closed_pending" => "closed", "reaper.closed_orphan" => "closed", "reaper.swept" => "stopped",
      "reaper.local_sandbox_stopped" => "stopped", "reaper.kubernetes_sandbox_deleted" => "deleted",
      "reaper.spend_reconciled" => "reconciled" }.each do |kind, outcome|
      expect(filter.record(entry.call(kind, { "status" => "failed" })))
        .to include("kind" => kind, "category" => "reaper", "outcome" => outcome)
    end
  end

  it "exports chargeback closes and exports by default" do
    expect(filter.record(entry.call("chargeback.closed", { "period" => "2026-10" }, run_id: nil)))
      .to include("category" => "chargeback", "outcome" => "closed", "run_id" => nil)
    expect(filter.record(entry.call("chargeback.exported", { "team" => "payments" }, run_id: nil)))
      .to include("category" => "chargeback", "outcome" => "exported")
  end

  it "covers quota refusals and operator actions, and leaves run lifecycle out by default" do
    expect(filter.record(entry.call("trigger_rejected", { "reason" => "quota_exceeded" }, run_id: nil)))
      .to include("category" => "quota", "outcome" => "refused", "run_id" => nil)
    expect(filter.record(entry.call("run.signaled", { "signal" => "cancel" }))).to include("category" => "admin")
    expect(filter.record(entry.call("slack.cancel"))).to include("category" => "admin", "outcome" => nil)
    expect(filter.record(entry.call("run_started"))).to be_nil
    expect(filter.record(entry.call("transcript.compacted"))).to be_nil
  end

  it "takes configured categories, extra kinds, redactions and hashes" do
    custom = described_class.new(categories: %w[run], kinds: %w[memory_* notify.message], redact: %w[call.arguments],
                                 hash: [])
    expect(custom.record(entry.call("run_started"))).to include("category" => "run")
    expect(custom.record(entry.call("memory_set",
                                    { "key" => "k" }))).to include("category" => "audit", "kind" => "memory_set")
    expect(custom.record(entry.call("notify.message"))).to include("category" => "audit")
    expect(custom.record(entry.call("notify"))).to be_nil
    expect(custom.record(entry.call("approval.requested"))).to be_nil
    detail = custom.record(entry.call("run_finished", { "call" => { "arguments" => { "a" => 1 } }, "accessor" => "a",
                                                        "arguments" => "kept" }))["detail"]
    expect(detail).to eq("call" => { "arguments" => "[redacted]" }, "accessor" => "a", "arguments" => "kept")
    expect(custom.record(entry.call("run_finished", { "call" => "flat" }))["detail"]).to eq("call" => "flat")
    deep = described_class.new(categories: %w[run], redact: %w[call.arguments.token_name], hash: [])
    expect(deep.record(entry.call("run_started", { "call" => "flat" }))["detail"]).to eq("call" => "flat")
    expect { described_class.new(categories: %w[approval chatter]) }
      .to raise_error(described_class::ConfigError, /unknown SIEM categories: chatter/)
  end

  it "keeps the record when the timestamp does not parse" do
    expect(filter.record(entry.call("slack.cancel", created_at: "yesterday"))["ts_ms"]).to be_nil
  end
end

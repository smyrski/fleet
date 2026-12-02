# typed: false
# frozen_string_literal: true

require "fleet/brain"
require_relative "../../../support/factories"

RSpec.describe Fleet::Brain::Activities::RegistryRecordToolCalls do
  let(:registry) { Fleet::Registry::MemoryStore.new }
  let(:now) { [Time.utc(2026, 11, 1, 12, 0, 0)] }
  let(:activity) { described_class.new(registry: registry, clock: -> { now[0] }) }
  let(:call) { Fleet::Contracts::ToolCall.new(id: "d", name: "k8s__delete", arguments: { "pod" => "x" }) }
  let(:decision) { Fleet::Contracts::PolicyDecision.new(action: "require_approval", source: "yaml", reason: "r") }

  define_method(:entry) do |status, **extra|
    Fleet::Workflows::Payloads::ToolCallEntry.new(turn: 2, call: call, idempotency_key: "run_1:2:d", source: "mcp",
                                                  server: "k8s", status: status, decision: decision,
                                                  approval_id: "run_1:2:d", **extra)
  end

  define_method(:record) do |*entries|
    activity.execute(Fleet::Workflows::Payloads::RecordToolCallsInput.new(run_id: "run_1", calls: entries).to_h)
  end

  it "upserts each call by idempotency key, keeping the first write's timestamp" do
    expect(record(entry("awaiting_approval"))).to eq({ "recorded" => 1 })
    now[0] = Time.utc(2026, 11, 1, 12, 5, 0)
    record(entry("finished", result_status: "ok", duration_ms: 30, result_sha256: "abc", result_ref: "blob:r",
                             credentials_used: ["k8s"]))
    stored = registry.find_tool_call("run_1:2:d")
    expect(stored.to_h).to eq({ "run_id" => "run_1", "turn" => 2, "call" => call.to_h,
                                "idempotency_key" => "run_1:2:d", "source" => "mcp", "server" => "k8s",
                                "status" => "finished", "result_status" => "ok", "result_ref" => "blob:r",
                                "decision" => decision.to_h, "approval_id" => "run_1:2:d", "duration_ms" => 30,
                                "result_sha256" => "abc", "credentials_used" => ["k8s"],
                                "created_at" => "2026-11-01T12:00:00Z" })
  end

  it "audits a call once, when it first reaches a final status" do
    record(entry("started"))
    expect(registry.audit_for_run("run_1")).to be_empty
    record(entry("denied", result_sha256: "h"))
    record(entry("denied", result_sha256: "h")) # an activity retry
    events = registry.audit_for_run("run_1")
    expect(events.map(&:to_h)).to eq([{ "run_id" => "run_1", "kind" => "tool_call", "actor" => "agent",
                                        "detail" => { "tool_call_id" => "d", "name" => "k8s__delete", "turn" => 2,
                                                      "source" => "mcp", "server" => "k8s", "result_ref" => nil,
                                                      "arguments" => { "pod" => "x" }, "status" => "denied",
                                                      "result_status" => nil, "decision" => decision.to_h,
                                                      "approval_id" => "run_1:2:d", "result_sha256" => "h" },
                                        "created_at" => "2026-11-01T12:00:00Z" }])
  end

  it "audits a call recorded final on its first write" do
    record(Fleet::Workflows::Payloads::ToolCallEntry.new(turn: 1, call: call, idempotency_key: "run_1:1:d",
                                                         source: "unknown", status: "failed", result_status: "error"))
    expect(registry.audit_for_run("run_1").first.detail).to include("decision" => nil, "status" => "failed")
  end
end

# typed: false
# frozen_string_literal: true

require "fleet/control/sandbox_index"

RSpec.describe Fleet::Control::SandboxIndex do
  subject(:index) { described_class.new(store: store, clock: -> { Time.utc(2026, 10, 31, 12) }) }

  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:entry) do
    described_class::Entry.new(run_id: "run_1", sandbox_id: "local:42", mode: "local", task_queue: "sandbox-run_1",
                               accessor: "acc", recorded_at: "2026-10-31T12:00:00Z")
  end

  it "returns nil for an unknown run" do
    expect(index.lookup("nope")).to be_nil
  end

  it "records and looks up the latest entry for a run" do
    index.record(entry)
    index.record(described_class::Entry.from_hash(entry.to_h.merge("sandbox_id" => "local:43")))
    expect(index.lookup("run_1").sandbox_id).to eq("local:43")
    expect(index.lookup("run_1").accessor).to eq("acc")
  end

  it "clears an entry and ignores unrelated audit events" do
    index.record(entry)
    index.clear("run_1")
    store.record_audit(Fleet::Registry::AuditEvent.new(run_id: "run_1", kind: "other", created_at: "x"))
    expect(index.lookup("run_1")).to be_nil
    expect(store.audit_for_run("run_1").map(&:kind)).to eq([described_class::KIND, described_class::KIND, "other"])
  end
end

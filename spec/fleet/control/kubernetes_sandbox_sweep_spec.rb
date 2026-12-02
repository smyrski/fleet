# typed: false
# frozen_string_literal: true

require "fleet/control/kubernetes_sandbox_sweep"
require "support/factories"

RSpec.describe Fleet::Control::KubernetesSandboxSweep do
  subject(:sweep) do
    described_class.new(store: store, backend: backend, teardown: teardown, clock: -> { Time.utc(2026, 11, 9, 12) },
                        grace_ms: 600_000, batch: batch)
  end

  let(:batch) { 10 }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:backend) { typed_double(Fleet::Control::Sandbox::KubernetesBackend, delete: nil) }
  let(:teardown) { typed_double(Fleet::Control::RunTeardown, call: false) }

  define_method(:object) do |run_id, kind, created_at: "2026-11-09T10:00:00Z"|
    Fleet::Control::Sandbox::KubernetesBackend::Recorded.new(run_id: run_id, kind: kind, name: "fleet-run-#{run_id}",
                                                             created_at: created_at)
  end

  define_method(:run) { |id, status| store.create_run(Factories.run_record(run_id: id, status: status)) }

  it "deletes the objects of closed runs and of long-unknown runs, never of active or freshly started ones" do
    run("done", "failed")
    run("live", "running")
    run("queued", "pending")
    allow(teardown).to receive(:call).with("done").and_return(true)
    allow(backend).to receive(:recorded).and_return(
      [object("done", "Pod"), object("done", "Secret"), object("live", "Pod"), object("queued", "Pod"),
       object("stray", "Pod"), object("fresh", "Pod", created_at: "2026-11-09T11:55:00Z"),
       object("undated", "Pod", created_at: nil)]
    )
    errors = {}
    expect(sweep.sweep(errors: errors)).to eq(%w[done stray])
    expect(errors).to eq({})
    expect(backend).to have_received(:delete).thrice
    expect(teardown).to have_received(:call).with("stray")
    audit = store.audit_for_run("done").find { |e| e.kind == "reaper.kubernetes_sandbox_deleted" }
    expect(audit.to_h).to include("actor" => "reaper", "created_at" => "2026-11-09T12:00:00Z",
                                  "detail" => { "objects" => ["Pod/fleet-run-done", "Secret/fleet-run-done"],
                                                "run_status" => "failed", "indexed" => true })
    expect(store.audit_for_run("stray").last.detail).to include("run_status" => "unknown", "indexed" => false)
  end

  context "with a small batch" do
    let(:batch) { 1 }

    it "handles at most a batch of runs per tick and records a failure for one run" do
      run("a", "failed")
      run("b", "failed")
      allow(backend).to receive(:recorded).and_return([object("a", "Pod"), object("b", "Pod")])
      allow(teardown).to receive(:call).with("a").and_raise("vault down")
      errors = {}
      expect(sweep.sweep(errors: errors)).to eq([])
      expect(errors).to eq("a" => "RuntimeError: vault down")
      expect(teardown).not_to have_received(:call).with("b")
    end
  end
end

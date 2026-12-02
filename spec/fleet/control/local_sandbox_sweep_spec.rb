# typed: false
# frozen_string_literal: true

require "fleet/control/local_sandbox_sweep"
require "support/factories"

RSpec.describe Fleet::Control::LocalSandboxSweep do
  subject(:sweep) do
    described_class.new(store: store, backend: backend, teardown: teardown, clock: -> { Time.utc(2026, 11, 1, 12) })
  end

  let(:teardown) { typed_double(Fleet::Control::RunTeardown, revoke: []) }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:backend) { typed_double(Fleet::Control::Sandbox::LocalBackend, stop: nil) }
  let(:index) { Fleet::Control::SandboxIndex.new(store: store) }

  define_method(:sandbox) do |run_id, pid, orphaned: false|
    Fleet::Control::Sandbox::LocalBackend::Recorded.new(run_id: run_id, pid: pid, orphaned: orphaned)
  end

  define_method(:run) do |id, status|
    store.create_run(Factories.run_record(run_id: id, status: status))
  end

  it "stops sandboxes of closed runs and of unknown orphaned runs, never those of active runs" do
    %w[pending running waiting_human waiting_approval].each_with_index { |s, i| run("active#{i}", s) }
    run("done", "succeeded")
    run("lost", "failed")
    index.record(Fleet::Control::SandboxIndex::Entry.new(run_id: "lost", sandbox_id: "local:12", mode: "local",
                                                         task_queue: "q", accessor: "acc-lost", recorded_at: "x"))
    recorded = (0..3).map { |i| sandbox("active#{i}", 100 + i, orphaned: true) } +
               [sandbox("done", 11), sandbox("lost", 12), sandbox("stray", 13, orphaned: true),
                sandbox("elsewhere", 14)]
    allow(backend).to receive(:recorded).and_return(recorded)
    errors = {}

    expect(sweep.sweep(errors: errors)).to eq(%w[done lost stray])
    expect(errors).to eq({})
    expect(backend).to have_received(:stop).exactly(3).times
    expect(backend).to have_received(:stop).with(run_id: "done", sandbox_id: "local:11")
    expect(backend).to have_received(:stop).with(run_id: "stray", sandbox_id: "local:13")
    expect(index.lookup("lost")).to be_nil
    expect(teardown).to have_received(:revoke).with("lost", "acc-lost") # the run's token goes with its process
    expect(teardown).to have_received(:revoke).with("done", nil)
    expect(teardown).to have_received(:revoke).with("stray", nil)
    stray = store.audit_for_run("stray").find { |e| e.kind == "reaper.local_sandbox_stopped" }
    expect(stray.to_h).to include("actor" => "reaper", "created_at" => "2026-11-01T12:00:00Z",
                                  "detail" => { "sandbox_id" => "local:13", "run_status" => "unknown",
                                                "orphaned" => true })
    expect(store.audit_for_run("done").last.detail).to include("run_status" => "succeeded", "orphaned" => false)
  end

  it "records a failure for one sandbox and moves on" do
    run("a", "failed")
    run("b", "failed")
    allow(backend).to receive(:recorded).and_return([sandbox("a", 1), sandbox("b", 2)])
    allow(backend).to receive(:stop).with(run_id: "a", sandbox_id: "local:1").and_raise(Errno::EACCES)
    errors = {}
    expect(sweep.sweep(errors: errors)).to eq(["b"])
    expect(errors).to eq("a" => "Errno::EACCES: Permission denied")
  end
end

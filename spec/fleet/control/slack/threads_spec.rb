# typed: false
# frozen_string_literal: true

require "fleet/control/slack/threads"
require "support/factories"
require "support/slack_helpers"

RSpec.describe Fleet::Control::Slack::Threads do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:now) { "2026-10-31T00:00:00Z" }

  define_method(:register) do
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                   bundle_uri: "b.tar", plan: Factories.run_plan, created_at: now
                                 ))
  end

  it "records one thread per run with its caller and reads it back" do
    expect(described_class.record_thread(store, run_id: "run_1", conversation: SlackHelpers.thread, caller: "U1",
                                                now: now)).to be(true)
    other = SlackHelpers.thread(thread_ts: "9.9")
    expect(described_class.record_thread(store, run_id: "run_1", conversation: other, caller: "U2", now: now))
      .to be(false)
    expect(described_class.thread_for(store, "run_1").to_h)
      .to eq("type" => "slack_thread", "channel" => "C0123", "thread" => "1730000000.000100")
    expect(described_class.caller_for(store, "run_1")).to eq("U1")
    expect(store.audit_for_run("run_1").map(&:actor)).to eq(["user:U1"])
  end

  it "records platform-opened threads without a caller" do
    described_class.record_thread(store, run_id: "run_1", conversation: SlackHelpers.thread, caller: nil, now: now)
    expect(described_class.caller_for(store, "run_1")).to be_nil
    expect(store.audit_for_run("run_1").first.actor).to eq("platform")
    expect(described_class.thread_for(store, "run_2")).to be_nil
    expect(described_class.caller_for(store, "run_2")).to be_nil
  end

  it "finds the newest active run in a thread whose own workflow started" do
    register
    run = ->(id, **o) { store.create_run(Factories.run_record(run_id: id, workflow_id: "wf_#{id}", **o)) }
    run.call("run_old", started_at: "2026-10-30T00:00:00Z")
    run.call("run_new", status: "waiting_human")
    run.call("run_done", status: "succeeded", started_at: "2026-11-01T00:00:00Z")
    run.call("run_other")
    # Newer, but still pending: it may have lost the Temporal start race (the gateway cancels
    # those), so it is not routed to; nor is a row that names no workflow at all.
    run.call("run_loser", status: "pending", started_at: "2026-11-01T00:00:00Z", workflow_id: "wf_run_new")
    store.create_run(Factories.run_record(run_id: "run_unnamed", started_at: "2026-11-01T00:00:00Z"))
    %w[run_old run_new run_done run_loser run_unnamed].each do |id|
      described_class.record_thread(store, run_id: id, conversation: SlackHelpers.thread, caller: "U1", now: now)
    end
    described_class.record_thread(store, run_id: "run_other", conversation: SlackHelpers.thread(channel: "C9"),
                                         caller: "U1", now: now)
    expect(described_class.find_run(store, channel: "C0123", thread: "1730000000.000100").run_id).to eq("run_new")
    expect(described_class.find_run(store, channel: "C0123", thread: "nope")).to be_nil
  end

  it "tracks the latest progress message and posts by idempotency key" do
    expect(described_class.progress_for(store, "run_1")).to be_nil
    described_class.record_progress(store, run_id: "run_1", posted: { "channel" => "C1", "ts" => "1" }, now: now)
    described_class.record_progress(store, run_id: "run_1", posted: { "channel" => "C1", "ts" => "2" }, now: now)
    expect(described_class.progress_for(store, "run_1")).to eq("channel" => "C1", "ts" => "2")

    expect(described_class.posted_for(store, "run_1", "k")).to be_nil
    described_class.record_posted(store, run_id: "run_1", key: "k", posted: { "channel" => "C1", "ts" => "3" },
                                         now: now)
    expect(described_class.posted_for(store, "run_1", "k")).to eq("channel" => "C1", "ts" => "3")
    expect(described_class.posted_for(store, "run_1", "other")).to be_nil
  end
end

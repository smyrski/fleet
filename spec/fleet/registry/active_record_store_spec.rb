# typed: false
# frozen_string_literal: true

require "rails_helper"
require "support/registry_store_examples"
require "support/releases_examples"
require "support/streams_examples"
require "support/approval_tokens_examples"

RSpec.describe Fleet::Registry::ActiveRecordStore do
  subject(:store) { described_class.new }

  it_behaves_like "a registry store"
  it_behaves_like "registry releases"
  it_behaves_like "registry streams"
  it_behaves_like "registry approval tokens"

  it "answers a re-sent event whose receipt names a run it no longer has as a duplicate" do
    record = Factories.run_record(run_id: "r1", trigger_id: "evt_x", status: "pending", workflow_id: "wf-x")
    store.admit_run(record, max_parallel: 1, now_ms: 1_000, window_ms: 60_000)
    Registry::Run.where(run_id: "r1").delete_all
    expect(store.redeliver(event_id: "evt_x", workflow_id: "wf-x", now_ms: 50_000, window_ms: 60_000,
                           lease_ms: 1).to_h).to eq("status" => "duplicate", "owner_run_id" => "r1")
  end

  it "stores binary blob content byte-for-byte" do
    bytes = (0..255).to_a.pack("C*")
    ref = store.put_blob(bytes, content_type: "application/octet-stream")
    expect(store.get_blob(ref).b).to eq(bytes)
  end

  it "connects ActiveRecord to a URL for processes outside the Rails server" do
    allow(ActiveRecord::Base).to receive(:establish_connection)
    allow(ActiveRecord::Base).to receive(:connected?).and_return(false, true)
    expect(described_class.connect("postgres://db/fleet")).to be_a(described_class)
    expect(ActiveRecord::Base).to have_received(:establish_connection).with("postgres://db/fleet").once
    expect(described_class.connect("postgres://db/fleet")).to be_a(described_class) # already connected
    expect(ActiveRecord::Base).to have_received(:establish_connection).once
  end

  it "locks the platform, team and agent rows in that order, each only when its cap applies" do
    locked = []
    allow(Registry::Counter).to receive(:lock).and_wrap_original do |original|
      relation = original.call
      allow(relation).to receive(:find_by!).and_wrap_original do |find, **key|
        locked << key.fetch(:key)
        find.call(**key)
      end
      relation
    end
    reserve = lambda do |run_id, **caps|
      store.reserve_quota(agent: Factories.agent_ref, run_id: run_id, amount_usd_micros: 1, daily_cap_micros: 5,
                          monthly_cap_micros: nil, now: "2026-10-31T12:00:00Z", **caps)
      locked.slice!(0..)
    end
    agent = "quota:payments/k8s-alert-triage"
    expect(reserve.call("r1", platform_daily_cap_micros: 9, team_daily_cap_micros: 9))
      .to eq(["quota:platform", "quota:team:payments", agent])
    expect(reserve.call("r2", team_monthly_cap_micros: 9)).to eq(["quota:team:payments", agent])
    expect(reserve.call("r3")).to eq([agent]) # a critical trigger bypassing both caps
  end

  it "backs every registry table with an ActiveRecord model" do
    models = [Registry::AgentVersion, Registry::TriggerEvent, Registry::Run, Registry::Message, Registry::ToolCall,
              Registry::Cost, Registry::Approval, Registry::AuditEvent, Registry::Blob]
    expect(models.map(&:table_name)).to eq(%w[agent_versions trigger_events runs messages tool_calls costs approvals
                                              audit_events blobs])
    expect(models.map(&:record_timestamps).uniq).to eq([false])
  end
end

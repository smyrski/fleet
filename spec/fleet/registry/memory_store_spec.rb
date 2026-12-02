# typed: false
# frozen_string_literal: true

require "fleet"
require "support/registry_store_examples"
require "support/releases_examples"
require "support/streams_examples"
require "support/approval_tokens_examples"

RSpec.describe Fleet::Registry::MemoryStore do
  subject(:store) { described_class.new }

  it_behaves_like "a registry store"
  it_behaves_like "registry releases"
  it_behaves_like "registry streams"
  it_behaves_like "registry approval tokens"

  it "answers a re-sent event whose receipt names a run it no longer has as a duplicate" do
    forgetful = described_class.new
    record = Factories.run_record(run_id: "r1", trigger_id: "evt_x", status: "pending", workflow_id: "wf-x")
    forgetful.admit_run(record, max_parallel: 1, now_ms: 1_000, window_ms: 60_000)
    allow(forgetful).to receive(:get_run).and_return(nil)
    expect(forgetful.redeliver(event_id: "evt_x", workflow_id: "wf-x", now_ms: 50_000, window_ms: 60_000,
                               lease_ms: 1).to_h).to eq("status" => "duplicate", "owner_run_id" => "r1")
  end
end

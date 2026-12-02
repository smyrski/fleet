# typed: false
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fleet::Registry::ActiveRecordStore::SiemFeed do
  let(:store) { Fleet::Registry::ActiveRecordStore.new }
  let(:feed) { store.siem_feed }

  # Records an audit event and answers its id.
  let(:audit) do
    lambda do |kind|
      store.record_audit(Fleet::Registry::AuditEvent.new(run_id: "run_1", kind: kind, detail: { "n" => kind },
                                                         created_at: "2026-11-08T12:00:00Z"))
      Registry::AuditEvent.maximum(:id)
    end
  end

  it "reads audit rows after an id, in order, with their ids" do
    first = audit.call("a")
    second = audit.call("b")
    third = audit.call("c")
    entries = feed.entries_after(first, 10)
    expect(entries.map(&:id)).to eq([second, third])
    expect(entries.first.event.to_h).to include("kind" => "b", "detail" => { "n" => "b" })
    expect(feed.entries_after(first, 1).map(&:id)).to eq([second])
  end

  it "keeps a cursor per sink in the cursors table and leaves it alone when a pass fails" do
    seen = []
    expect(feed.claim("main") { |last| (seen << last) && 41 }).to be(true)
    expect(feed.claim("main") { |last| (seen << last) && 42 }).to be(true)
    expect(feed.claim("other") { |last| (seen << last) && last }).to be(true)
    expect { feed.claim("main") { raise "sink down" } }.to raise_error("sink down")
    expect(feed.claim("main") { |last| (seen << last) && last }).to be(true)
    expect(seen).to eq([0, 41, 0, 42])
    row = Registry::Cursor.find("siem:main").attributes
    expect(row).to include("value" => "42", "version" => 3)
  end

  it "starts a new cursor at the newest audit id when asked, and only on its first claim" do
    audit.call("a")
    newest = audit.call("b")
    seen = []
    feed.claim("fresh", from_latest: true) { |last| (seen << last) && last }
    audit.call("c")
    feed.claim("fresh", from_latest: true) { |last| (seen << last) && last }
    feed.claim("old", from_latest: false) { |last| (seen << last) && last }
    expect(seen).to eq([newest, newest, 0])
  end

  it "reports a claim another exporter holds" do
    relation = instance_double(ActiveRecord::Relation, find_by: nil)
    allow(Registry::Cursor).to receive(:lock).with("FOR UPDATE SKIP LOCKED").and_return(relation)
    expect(feed.claim("main") { raise "not run" }).to be(false)
  end
end

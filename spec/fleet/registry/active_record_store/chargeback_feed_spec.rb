# typed: false
# frozen_string_literal: true

require "rails_helper"
require "support/chargeback_memory_feed"

RSpec.describe Fleet::Registry::ActiveRecordStore::ChargebackFeed do
  let(:store) { Fleet::Registry::ActiveRecordStore.new }
  let(:feed) { store.chargeback_feed }

  define_method(:store_statement) do |team|
    statement = ChargebackMemoryFeed.statement(team)
    Registry::ChargebackStatement.create!(period: "2026-10", team: team, format_version: 1,
                                          total_usd_micros: statement.total_usd_micros,
                                          document: statement.to_json_document, digest: statement.digest,
                                          closed_at: "2026-11-01T00:00:00Z").id
  end

  it "reads closed statements after an id, in order" do
    first = store_statement("a")
    second = store_statement("b")
    entry = feed.statement_after(first)
    expect([entry.id, entry.statement.team, entry.digest]).to eq([second, "b", entry.statement.digest])
    expect(feed.statement_after(second)).to be_nil
  end

  it "keeps a cursor per destination and rolls back the cursor and the audit with a failed delivery" do
    id = store_statement("a")
    entry = feed.statement_after(0)
    expect(feed.claim("erp") { |last| last }).to be(true)
    expect { feed.claim("erp") { (feed.exported(entry, "erp") || true) && raise("down") } }.to raise_error("down")
    expect(Registry::AuditEvent.where(kind: "chargeback.exported").count).to eq(0)
    seen = []
    expect(feed.claim("erp") { |last| (seen << last) && feed.exported(entry, "erp") && id }).to be(true)
    expect(seen).to eq([0])
    expect(Registry::Cursor.find("chargeback:erp").attributes).to include("value" => id.to_s, "version" => 2)
    audit = Registry::AuditEvent.find_by(kind: "chargeback.exported")
    expect(JSON.parse(audit.detail)).to include("statement_id" => id, "period" => "2026-10", "team" => "a",
                                                "destination" => "erp", "total_usd_micros" => 42,
                                                "idempotency_key" => "fleet-chargeback-2026-10-a-v1")
  end

  it "answers false when the cursor row is held elsewhere" do
    relation = Registry::Cursor.lock("FOR UPDATE SKIP LOCKED")
    allow(Registry::Cursor).to receive(:lock).and_return(relation)
    allow(relation).to receive(:find_by).and_return(nil)
    expect(feed.claim("erp") { raise "not run" }).to be(false)
  end
end

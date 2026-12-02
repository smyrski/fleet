# typed: false
# frozen_string_literal: true

require "rails_helper"
require "support/factories"

RSpec.describe Fleet::Registry::ActiveRecordStore::ChargebackBook do
  let(:store) { Fleet::Registry::ActiveRecordStore.new }
  let(:now) { +"2026-11-10T09:00:00Z" }
  let(:cost_centers) do
    Fleet::Chargeback::CostCenters.new(teams: { "payments" => "CC-100" }, agents: { "payments/fraud" => "CC-200" })
  end
  let(:book) { described_class.new(cost_centers: cost_centers, clock: -> { now }) }
  let(:september) { Fleet::Chargeback::Period.parse("2026-09") }
  let(:october) { Fleet::Chargeback::Period.parse("2026-10") }

  define_method(:run) do |run_id, team, name, root: run_id|
    lineage = Factories.lineage(root_run_id: root, parent_run_id: root == run_id ? nil : root,
                                depth: root == run_id ? 0 : 1)
    store.create_run(Factories.run_record(run_id: run_id, agent: Factories.agent_ref(team: team, name: name),
                                          lineage: lineage))
  end

  define_method(:cost) do |run_id, team, name, micros, at, turn: 1, root: run_id| # rubocop:disable Metrics/ParameterLists
    store.record_cost(Fleet::Registry::CostRecord.new(
                        run_id: run_id, turn: turn, agent: Factories.agent_ref(team: team, name: name),
                        root_run_id: root, provider: "anthropic", model: "claude-sonnet-4-5",
                        usage: Fleet::Contracts::Usage.new(input_tokens: 10), cost_usd_micros: micros, created_at: at
                      ))
  end

  define_method(:summary) do |report|
    report.statements.to_h do |s|
      [s.team, s.lines.map do |l|
        [l.agent, l.spent_by, l.origin_period, l.cost_usd_micros]
      end]
    end
  end

  before do
    run("r1", "payments", "triage")
    run("r1_s1", "search", "helper", root: "r1")
    run("r2", "search", "indexer")
    run("r3", "payments", "fraud")
    cost("r1", "payments", "triage", 1_000_001, "2026-09-30T23:59:59Z")
    cost("r1_s1", "search", "helper", 250_003, "2026-09-30T23:59:59Z", root: "r1")
    cost("r2", "search", "indexer", 7, "2026-09-15T00:00:00Z")
    cost("r1", "payments", "triage", 5, "2026-10-01T00:00:00Z", turn: 2)
    cost("r3", "payments", "fraud", 40, "2026-10-02T00:00:00Z")
    cost("gone", "unknown", "unknown", 3, "2026-10-03T00:00:00Z")
  end

  it "rolls subagent spend up to the root run's team and reconciles a date range to the ledger" do
    report = book.range(Fleet::Chargeback::Window.parse("2026-09-01", "2026-10-01"))
    expect(report.status).to eq("range")
    expect(summary(report)).to eq(
      "payments" => [["triage", "payments/triage", "2026-09", 1_000_001],
                     ["triage", "search/helper", "2026-09", 250_003]],
      "search" => [["indexer", "search/indexer", "2026-09", 7]]
    )
    expect(report.total_usd_micros).to eq(1_250_011)
    expect(report).to be_reconciled
    expect(report.statements.first.lines.map(&:cost_center)).to eq(%w[CC-100 CC-100])
    expect(report.unmapped_usd_micros).to eq(7)
    expect(report.statements.first.adjustments_usd_micros).to eq(0)
  end

  it "books per-agent overrides and surfaces a run with no row as its own team, unmapped" do
    report = book.period(october)
    expect(report.status).to eq("open")
    payments = report.statements.find { |s| s.team == "payments" }
    expect(payments.lines.map { |l| [l.agent, l.cost_center] }).to eq([%w[triage CC-100], %w[fraud CC-200]])
    unknown = report.statements.find { |s| s.team == "unknown" }
    expect(unknown.unmapped_usd_micros).to eq(3)
    # September is not closed, so its rows are not October's to bill.
    expect(report.total_usd_micros).to eq(48)
    expect(report).to be_reconciled
  end

  it "refuses to close a month that has not ended or one with an earlier month open" do
    expect { book.close(Fleet::Chargeback::Period.parse("2026-11"), actor: "ops") }
      .to raise_error(Fleet::Chargeback::CloseRefused, /2026-11 has not ended \(it ends 2026-12-01T00:00:00Z\)/)
    expect { book.close(october, actor: "ops") }
      .to raise_error(Fleet::Chargeback::CloseRefused, "2026-09 holds unbilled spend and is not closed: close it " \
                                                       "before 2026-10")
    expect(Registry::ChargebackPeriod.count).to eq(0)
    expect(Registry::Cost.where.not(billed_period: nil).count).to eq(0)
  end

  it "closes a month once, snapshots it, and bills a late row as the next month's adjustment" do
    closed, created = book.close(september, actor: "api:alice")
    expect(created).to be(true)
    expect(closed).to have_attributes(status: "closed", period: "2026-09", closed_by: "api:alice",
                                      closed_at: now, total_usd_micros: 1_250_011, ledger_usd_micros: 1_250_011)
    expect(closed).to be_reconciled
    expect(Registry::Cost.where(billed_period: "2026-09").count).to eq(3)

    again, created_again = book.close(september, actor: "api:bob")
    expect(created_again).to be(false)
    expect(again.to_h).to eq(closed.to_h)

    # A retry of a billed row cannot change it; a late row of September stays unbilled.
    cost("r1", "payments", "triage", 999_999_999, "2026-09-30T23:59:59Z")
    cost("r2", "search", "indexer", 11, "2026-09-29T00:00:00Z", turn: 9)
    expect(Registry::Cost.where(run_id: "r1", turn: 1).pick(:cost_usd_micros)).to eq(1_000_001)
    expect(book.period(september).to_h).to eq(closed.to_h)

    preview = book.period(october)
    search = preview.statements.find { |s| s.team == "search" }
    expect(search.lines.map { |l| [l.origin_period, l.cost_usd_micros] }).to eq([["2026-09", 11]])
    expect(search.adjustments_usd_micros).to eq(11)
    expect(search.to_h["lines"].first["adjustment"]).to be(true)

    october_closed, = book.close(october, actor: "ops")
    unclosed = ->(report) { report.statements.map { |s| s.to_h.except("closed_at", "closed_by", "status") } }
    expect(unclosed.call(october_closed)).to eq(unclosed.call(preview))
    expect(october_closed.adjustments_usd_micros).to eq(11)
    expect(october_closed).to be_reconciled
    expect(book.periods.map(&:period)).to eq(%w[2026-10 2026-09])
    expect(book.periods.last).to have_attributes(statements: 2, rows: 3, total_usd_micros: 1_250_011)

    audit = Registry::AuditEvent.where(kind: "chargeback.closed").order(:id).map { |e| JSON.parse(e.detail) }
    expect(audit.first).to include("period" => "2026-09", "teams" => %w[payments search], "rows" => 3,
                                   "total_usd_micros" => 1_250_011, "unmapped_usd_micros" => 7)
    expect(audit.first["statements"].keys).to eq(%w[payments search])
    expect(audit.last).to include("period" => "2026-10", "adjustments_usd_micros" => 11)
  end

  it "stores each statement's document and digest" do
    book.close(september, actor: "ops")
    row = Registry::ChargebackStatement.find_by(period: "2026-09", team: "payments")
    document = JSON.parse(row.document)
    expect(row.digest).to eq("sha256:#{Digest::SHA256.hexdigest(row.document)}")
    expect(document).to include("format" => "fleet.chargeback/v1", "team" => "payments", "status" => "closed",
                                "idempotency_key" => "fleet-chargeback-2026-09-payments-v1")
    expect(row.attributes).to include("format_version" => 1, "total_usd_micros" => 1_250_004,
                                      "unmapped_usd_micros" => 0)
  end

  it "is the store's chargeback book" do
    expect(store.chargeback(cost_centers)).to be_a(described_class)
    expect(described_class.new(cost_centers: cost_centers).range(october.window).total_usd_micros).to eq(48)
  end
end

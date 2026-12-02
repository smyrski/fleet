# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/chargeback"

RSpec.describe Fleet::Chargeback::Report do
  let(:centers) { Fleet::Chargeback::CostCenters.new(teams: { "payments" => "CC, \"main\"" }) }
  let(:statements) do
    Fleet::Chargeback::Statement.build(
      [line("search", 7), line("payments", 1_234_567), line("payments", 5, origin: "2026-09"),
       line("payments", 10, agent: "triage", spent_by: "search/helper")],
      cost_centers: centers, status: "closed", from: "2026-10-01T00:00:00Z", to: "2026-11-01T00:00:00Z",
      period: "2026-10", closed_at: "2026-11-02T00:00:00Z", closed_by: "ops"
    )
  end
  let(:report) do
    described_class.new(status: "closed", from: "2026-10-01T00:00:00Z", to: "2026-11-01T00:00:00Z", period: "2026-10",
                        closed_at: "2026-11-02T00:00:00Z", closed_by: "ops", statements: statements,
                        ledger_usd_micros: 1_234_589)
  end

  define_method(:line) do |team, micros, origin: "2026-10", agent: "triage", spent_by: "#{team}/#{agent}"|
    Fleet::Chargeback::Line.new(team: team, agent: agent, spent_by: spent_by, provider: "anthropic",
                                model: "claude-sonnet-4-5", origin_period: origin, calls: 2, cost_usd_micros: micros)
  end

  it "builds one statement per team with adjustments, unmapped spend and integer summaries" do
    expect(statements.map(&:team)).to eq(%w[payments search])
    payments = statements.first
    expect(payments.lines.map(&:origin_period)).to eq(%w[2026-09 2026-10 2026-10])
    expect([payments.total_usd_micros, payments.adjustments_usd_micros, payments.unmapped_usd_micros, payments.calls])
      .to eq([1_234_582, 5, 0, 6])
    document = payments.to_h
    expect(document).to include("current_usd_micros" => 1_234_577,
                                "idempotency_key" => "fleet-chargeback-2026-10-payments-v1")
    expect(document["by_agent"]).to eq([{ "agent" => "triage", "calls" => 6, "cost_usd_micros" => 1_234_582 }])
    expect(document["by_model"]).to eq([{ "provider" => "anthropic", "model" => "claude-sonnet-4-5", "calls" => 6,
                                          "cost_usd_micros" => 1_234_582 }])
    expect(statements.last.unmapped_usd_micros).to eq(7)
    expect(statements.last.to_h["by_cost_center"]).to eq([{ "cost_center" => nil, "calls" => 2,
                                                            "cost_usd_micros" => 7 }])
  end

  it "round-trips a statement through its document with a stable digest" do
    payments = statements.first
    copy = Fleet::Chargeback::Statement.from_h(JSON.parse(payments.to_json_document))
    expect(copy.to_h).to eq(payments.to_h)
    expect(copy.digest).to eq(payments.digest)
    expect(copy.digest).to start_with("sha256:")
  end

  it "keys a range statement by its window and counts no adjustments without a period" do
    range = Fleet::Chargeback::Statement.new(team: "a", status: "range", from: "x", to: "y",
                                             lines: [line("a", 1, origin: "2026-01")])
    expect(range.idempotency_key).to eq("fleet-chargeback-x..y-a-v1")
    expect(range.adjustments_usd_micros).to eq(0)
  end

  it "reconciles to the ledger and narrows to teams" do
    expect(report).to be_reconciled
    expect(report.for_teams(nil)).to be(report)
    narrowed = report.for_teams(["search"])
    expect([narrowed.statements.map(&:team), narrowed.total_usd_micros,
            narrowed.ledger_usd_micros]).to eq([["search"], 7, 7])
    expect(narrowed.to_h).to include("status" => "closed", "period" => "2026-10", "closed_by" => "ops",
                                     "unmapped_usd_micros" => 7, "reconciled" => true)
    expect(described_class.new(status: "range", from: "a", to: "b", ledger_usd_micros: 1)).not_to be_reconciled
  end

  it "renders JSON and RFC 4180 CSV with exact six-place decimals" do
    expect(JSON.parse(report.render("json"))).to eq(JSON.parse(JSON.generate(report.to_h)))
    rows = report.render("csv").split("\r\n")
    expect(rows.first).to eq(described_class::CSV_COLUMNS.join(","))
    expect(rows[2]).to eq('2026-10,2026-10-01T00:00:00Z,2026-11-01T00:00:00Z,closed,payments,"CC, ""main""",false,' \
                          "triage,payments/triage,anthropic,claude-sonnet-4-5,2026-10,false,2,1234567,1.234567")
    expect(rows[1]).to end_with(",2026-09,true,2,5,0.000005")
    expect(rows.last).to eq("2026-10,2026-10-01T00:00:00Z,2026-11-01T00:00:00Z,closed,search,,true,triage," \
                            "search/triage,anthropic,claude-sonnet-4-5,2026-10,false,2,7,0.000007")
    expect(described_class.csv_field("a\nb")).to eq("\"a\nb\"")
  end
end

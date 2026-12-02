# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/chargeback"

RSpec.describe Fleet::Chargeback::CostCenters do
  let(:source) { "values.yaml" }

  it "reads team cost centers and per-agent overrides next to the caps" do
    centers = described_class.parse(
      { "teams" => { "payments" => { "daily_usd" => 5, "cost_center" => "CC-4100",
                                     "agents" => { "fraud" => { "cost_center" => 4180 }, "plain" => {} } },
                     "search" => { "daily_usd" => 1 }, "uncapped" => nil } }, source: source
    )
    expect(centers.teams).to eq("payments" => "CC-4100")
    expect(centers.agents).to eq("payments/fraud" => "4180")
    expect(centers.for("payments", "fraud")).to eq("4180")
    expect(centers.for("payments", "triage")).to eq("CC-4100")
    expect(centers.for("search", "x")).to be_nil
  end

  it "has no mapping without teams, and leaves a malformed teams block to the caps parser" do
    expect(described_class.parse({}, source: source).serialize).to eq("teams" => {}, "agents" => {})
    expect(described_class.parse({ "teams" => [] }, source: source).teams).to eq({})
  end

  it "names the key path of a malformed value" do
    expect { described_class.parse({ "teams" => { "a" => { "cost_center" => "" } } }, source: source) }
      .to raise_error(ArgumentError, /values.yaml: teams.a.cost_center must be a cost center code/)
    expect { described_class.parse({ "teams" => { "a" => { "cost_center" => 1.5 } } }, source: source) }
      .to raise_error(ArgumentError, /teams.a.cost_center/)
    expect { described_class.parse({ "teams" => { "a" => { "agents" => ["x"] } } }, source: source) }
      .to raise_error(ArgumentError, "values.yaml: teams.a.agents must be a mapping of agent name to {cost_center}")
    expect { described_class.parse({ "teams" => { "a" => { "agents" => { "x" => "CC" } } } }, source: source) }
      .to raise_error(ArgumentError, "values.yaml: teams.a.agents.x must be a mapping with only cost_center")
    expect do
      described_class.parse({ "teams" => { "a" => { "agents" => { "x" => { "daily_usd" => 1 } } } } }, source: source)
    end.to raise_error(ArgumentError, /agents.x must be a mapping with only cost_center/)
    expect do
      described_class.parse({ "teams" => { "a" => { "agents" => { "x" => { "cost_center" => "bad\n" } } } } },
                            source: source)
    end.to raise_error(ArgumentError, /teams.a.agents.x.cost_center must be a cost center code/)
  end
end

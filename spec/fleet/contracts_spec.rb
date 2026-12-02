# typed: false
# frozen_string_literal: true

require "fleet"
require "support/factories"

RSpec.describe Fleet::Contracts do
  it "round-trips RunInput through a string-keyed hash" do
    input = Factories.run_input
    h = input.to_h
    expect(h.keys).to all(be_a(String))
    expect(Fleet::Contracts::RunInput.from_hash(h).to_h).to eq(h)
  end

  it "formats agent refs as team/name" do
    expect(Factories.agent_ref.to_s).to eq("payments/k8s-alert-triage")
  end

  it "exposes the risk and status vocabularies" do
    expect(Fleet::Contracts::Risk::ALL).to include("read", "write", "destructive")
    expect(Fleet::Contracts::RunStatus::ALL).to include("running", "succeeded", "budget_exhausted")
    expect(Fleet::Contracts::ToolStatus::UNKNOWN_OUTCOME).to eq("unknown_outcome")
  end
end

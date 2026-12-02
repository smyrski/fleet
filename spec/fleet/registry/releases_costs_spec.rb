# typed: false
# frozen_string_literal: true

require "rails_helper"
require "support/factories"

# Releases#costs_for_run (what `fleet record` reads usage from), on both stores.
RSpec.describe Fleet::Registry::Releases do
  define_method(:cost) do |run_id, turn, model|
    Fleet::Registry::CostRecord.new(run_id: run_id, turn: turn, agent: Factories.agent_ref, root_run_id: "run_1",
                                    provider: "anthropic", model: model,
                                    usage: Fleet::Contracts::Usage.new(input_tokens: turn, cached_tokens: 2),
                                    cost_usd_micros: 7, created_at: "2026-11-08T00:00:00Z")
  end

  [Fleet::Registry::MemoryStore, Fleet::Registry::ActiveRecordStore].each do |klass|
    it "returns the run's own cost rows by turn on #{klass.name.split('::').last}" do
      store = klass.new
      [cost("run_1", 2, "a"), cost("run_1", 1, "a"), cost("run_1", 1, "b"), cost("child", 1, "a")].each do |c|
        store.record_cost(c)
      end
      rows = store.releases.costs_for_run("run_1")
      expect(rows.map { |c| [c.turn, c.model] }).to eq([[1, "a"], [1, "b"], [2, "a"]])
      expect(rows.first.to_h).to eq(cost("run_1", 1, "a").to_h)
      expect(store.releases.costs_for_run("none")).to eq([])
    end
  end
end

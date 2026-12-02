# typed: false
# frozen_string_literal: true

require "fleet/gateway/trigger_limits"

RSpec.describe Fleet::Gateway::TriggerLimits do
  let(:triggers) do
    [{ "type" => "api", "concurrency" => { "max_parallel" => 4 } },
     { "type" => "database", "concurrency" => { "max_parallel" => 2 } },
     { "type" => "database" },
     { "type" => "database", "concurrency" => { "max_parallel" => 0 } },
     "junk"]
  end

  it "returns the max_parallel of the indexed trigger of the given source" do
    expect(described_class.max_parallel(triggers, source: "database", index: 1)).to eq(2)
  end

  it "returns nil when the indexed trigger of the source is unlimited or invalid" do
    expect([2, 3].map { |i| described_class.max_parallel(triggers, source: "database", index: i) }).to all(be_nil)
  end

  it "falls back to the strictest trigger of the source without a usable index" do
    expect([nil, 0, 4, 9, -1, "1"].map { |i| described_class.max_parallel(triggers, source: "database", index: i) })
      .to all(eq(2))
    stricter = triggers + [{ "type" => "database", "concurrency" => { "max_parallel" => 1 } }]
    expect(described_class.max_parallel(stricter, source: "database")).to eq(1)
    expect(described_class.max_parallel(triggers, source: "api")).to eq(4)
  end

  it "returns nil for a source with no trigger or no limit" do
    expect(described_class.max_parallel(triggers, source: "slack")).to be_nil
    expect(described_class.max_parallel([{ "type" => "slack" }], source: "slack", index: 0)).to be_nil
  end
end

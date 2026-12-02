# typed: false
# frozen_string_literal: true

require "fleet/schema"
require "support/agent_fixture"

RSpec.describe Fleet::Schema::Export do
  let(:schemas_dir) { File.expand_path("../../../schemas", __dir__) }

  it "keeps schemas/*.json in sync with the Ruby schemas (run bin/export-schemas)" do
    expect(described_class.stale(schemas_dir)).to eq([])
  end

  it "writes both files and reports missing or changed ones as stale" do
    dir = AgentFixture.tmpdir
    expect(described_class.stale(dir)).to eq(["agent.schema.json", "tool.schema.json"])
    written = described_class.write(dir)
    expect(written.map { |p| File.basename(p) }).to eq(["agent.schema.json", "tool.schema.json"])
    expect(JSON.parse(File.read(written.first))["$id"]).to end_with("agent.schema.json")
    expect(described_class.stale(dir)).to eq([])
    File.write(File.join(dir, "tool.schema.json"), "{}")
    expect(described_class.stale(dir)).to eq(["tool.schema.json"])
  ensure
    FileUtils.rm_rf(dir)
  end
end

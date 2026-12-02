# typed: false
# frozen_string_literal: true

require "fleet/schema/database_trigger"

RSpec.describe Fleet::Schema::DatabaseTrigger do
  let(:config) do
    { "credential" => "db-ro", "target" => "postgresql://replica:5432/payments", "query" => "SELECT 1 WHERE :cursor",
      "cursor" => { "column" => "failed_at" }, "interval" => "2m" }
  end

  it "parses with defaults: initial now, per_row, cooldown equal to the interval" do
    trigger = described_class.parse(config)
    expect(trigger.serialize).to eq(
      "credential" => "db-ro", "target" => "postgresql://replica:5432/payments", "query" => "SELECT 1 WHERE :cursor",
      "cursor_column" => "failed_at", "cursor_initial" => "now", "interval_seconds" => 120, "mode" => "per_row",
      "cooldown_seconds" => 120
    )
    expect(trigger.driver).to eq("postgres")
  end

  it "takes the initial cursor, mode, dedupe key and cooldown when given" do
    trigger = described_class.parse(config.merge("cursor" => { "column" => "id", "initial" => 0 },
                                                 "mode" => "condition", "dedupe_key" => "{{ row.id }}",
                                                 "cooldown" => "1h"))
    expect([trigger.cursor_initial, trigger.mode, trigger.dedupe_key, trigger.cooldown_seconds])
      .to eq(["0", "condition", "{{ row.id }}", 3600])
  end

  it "binds :cursor but not a ::cursor cast" do
    expect("a > :cursor AND b = x::cursor".gsub(described_class::CURSOR_PLACEHOLDER, "$1"))
      .to eq("a > $1 AND b = x::cursor")
  end

  it "accepts a plain postgres target" do
    expect(described_class.target_errors("postgres://db.internal/payments?sslmode=require")).to eq([])
  end
end

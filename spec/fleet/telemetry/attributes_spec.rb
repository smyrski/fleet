# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/telemetry"
require "support/telemetry_helpers"

RSpec.describe Fleet::Telemetry::Attributes do
  it "keeps allowlisted keys with integer, boolean, string and string-array values" do
    cleaned = described_class.clean(
      { "gen_ai.usage.input_tokens" => 10, "fleet.wait.timed_out" => false, "mcp.method.name" => "tools/call",
        "gen_ai.response.finish_reasons" => ["end_turn", 3], "fleet.ok" => true }
    )
    expect(cleaned).to eq({ "gen_ai.usage.input_tokens" => 10, "fleet.wait.timed_out" => false,
                            "mcp.method.name" => "tools/call", "gen_ai.response.finish_reasons" => ["end_turn"],
                            "fleet.ok" => true })
  end

  it "drops unknown prefixes, malformed and secret-named keys, floats, nils and other values" do
    cleaned = described_class.clean(
      { "prompt" => "x", "fleet.Bad" => 1, "db.statement" => "select", "fleet.api_key" => "k", "fleet.cost" => 1.5,
        "fleet.none" => nil, "fleet.hash" => { "a" => 1 }, "fleet.list" => [1, 2] }
    )
    expect(cleaned).to eq({})
  end

  it "redacts secret-looking strings and truncates long ones" do
    cleaned = described_class.clean({ "fleet.note" => "Bearer abcdefghijkl", "fleet.long" => "x" * 300 })
    expect(cleaned).to eq({ "fleet.note" => "[redacted]", "fleet.long" => "x" * 256 })
  end

  describe Fleet::Telemetry::Span do
    include TelemetryHelpers

    it "sets cleaned attributes and marks errors on a recording span, and does nothing on NONE" do
      Fleet::Telemetry.span("s") { |span| span.set({ "fleet.a" => 1, "secret" => "x" }).error("tool sk-#{'a' * 20}") }
      span = span_named("s")
      expect(span.attributes).to eq({ "fleet.a" => 1 })
      expect(span.status.description).to eq("[redacted]")
      expect(Fleet::Telemetry::Span::NONE.set({ "fleet.a" => 1 }).error("x")).to be(Fleet::Telemetry::Span::NONE)
      expect(Fleet::Telemetry::Span::NONE.recording?).to be(false)
    end
  end
end

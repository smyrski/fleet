# typed: false
# frozen_string_literal: true

require "fleet/schema/units"

RSpec.describe Fleet::Schema::Units do
  describe ".duration_seconds" do
    it "parses every unit and bare integers" do
      expect(described_class.duration_seconds("30s")).to eq(30)
      expect(described_class.duration_seconds("10m")).to eq(600)
      expect(described_class.duration_seconds("2h")).to eq(7200)
      expect(described_class.duration_seconds("90d")).to eq(7_776_000)
      expect(described_class.duration_seconds("45")).to eq(45)
      expect(described_class.duration_seconds(7)).to eq(7)
    end

    it "rejects unknown formats" do
      expect { described_class.duration_seconds("2 hours") }.to raise_error(ArgumentError, /invalid duration/)
    end
  end

  describe ".bytes" do
    it "parses decimal, binary and bare sizes" do
      expect(described_class.bytes("1MB")).to eq(1_048_576)
      expect(described_class.bytes("512Mi")).to eq(512 * 1_048_576)
      expect(described_class.bytes("2Gi")).to eq(2 * (1024**3))
      expect(described_class.bytes("64KB")).to eq(65_536)
      expect(described_class.bytes("100")).to eq(100)
      expect(described_class.bytes(12)).to eq(12)
    end

    it "rejects unknown formats" do
      expect { described_class.bytes("1 TB") }.to raise_error(ArgumentError, /invalid size/)
    end
  end
end

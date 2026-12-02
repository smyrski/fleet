# typed: false
# frozen_string_literal: true

require "fleet/money"

RSpec.describe Fleet::Money do
  describe ".parse_usd" do
    it "parses decimal dollars exactly into integer micro-USD" do
      expect(described_class.parse_usd("5")).to be_an(Integer).and eq(5_000_000)
      expect(described_class.parse_usd("0.000001")).to eq(1)
      expect(described_class.parse_usd("123456789.123456")).to eq(123_456_789_123_456)
      expect(described_class.parse_usd(" 250.5 ")).to eq(250_500_000)
      expect(described_class.parse_usd("1e-6")).to eq(1)
      expect(described_class.parse_usd("2.5E+3")).to eq(2_500_000_000)
      expect(described_class.parse_usd(7)).to eq(7_000_000)
    end

    # A YAML number arrives as a Float; its shortest text is what the author wrote, so the
    # value is exact where Float multiplication is not.
    it "reads a Float through its decimal text, not its binary value" do
      expect(1.005 * 1_000_000).to eq(1_004_999.9999999999) # Float multiplication drifts below
      expect(described_class.parse_usd(1.005)).to eq(1_005_000)
      expect(described_class.parse_usd(5.1)).to eq(5_100_000)
      expect(described_class.parse_usd(1.0e-06)).to eq(1)
      expect(described_class.parse_usd(4096.000001)).to eq(4_096_000_001)
    end

    it "rejects more than six decimal places instead of rounding them away" do
      expect { described_class.parse_usd("0.0000001") }
        .to raise_error(described_class::InvalidAmount, /more than 6 decimal places/)
      expect { described_class.parse_usd("1.1234567") }.to raise_error(described_class::InvalidAmount)
      drifted = 0.1 + 0.2 # 0.30000000000000004
      expect { described_class.parse_usd(drifted) }.to raise_error(described_class::InvalidAmount)
      expect { described_class.parse_usd(1e-7) }.to raise_error(described_class::InvalidAmount)
    end

    it "rejects negative, empty and non-decimal text" do
      ["-1", "", "abc", "1.", ".5", "1,5", "0x10", "Infinity", "NaN", "1/3"].each do |text|
        expect { described_class.parse_usd(text) }
          .to raise_error(described_class::InvalidAmount, /not a non-negative decimal amount/), text
      end
      expect { described_class.parse_usd(-0.5) }.to raise_error(described_class::InvalidAmount)
      expect { described_class.parse_usd(Float::INFINITY) }.to raise_error(described_class::InvalidAmount)
    end
  end

  it "parses a hash of dollar fields into *_micros fields" do
    expect(described_class.micros_fields("daily_usd" => 25, "monthly_usd" => 0.5))
      .to eq("daily_usd_micros" => 25_000_000, "monthly_usd_micros" => 500_000)
    expect(described_class.micros_fields({})).to eq({})
  end

  it "describes why an amount would not parse" do
    expect(described_class.usd_error(1.5)).to be_nil
    expect(described_class.usd_error("2")).to be_nil
    expect(described_class.usd_error(0.1234567)).to include("more than 6 decimal places")
    expect(described_class.usd_error(true)).to eq("must be a number")
    expect(described_class.usd_error(nil)).to eq("must be a number")
  end

  describe ".decimal_usd" do
    it "renders exact six-place decimals with no currency sign" do
      expect(described_class.decimal_usd(0)).to eq("0.000000")
      expect(described_class.decimal_usd(1_234_567)).to eq("1.234567")
      expect(described_class.decimal_usd(12_345_678_901_234_567)).to eq("12345678901.234567")
      expect(described_class.decimal_usd(-5)).to eq("-0.000005")
    end
  end

  describe ".format_usd" do
    it "renders micros with integer division, rounding half up" do
      expect(described_class.format_usd(0)).to eq("$0.00")
      expect(described_class.format_usd(4_999)).to eq("$0.00")
      expect(described_class.format_usd(5_000)).to eq("$0.01")
      expect(described_class.format_usd(1_234_567)).to eq("$1.23")
      expect(described_class.format_usd(1_235_000)).to eq("$1.24")
      expect(described_class.format_usd(1_234_567, places: 4)).to eq("$1.2346")
      expect(described_class.format_usd(1_234_567, places: 6)).to eq("$1.234567")
      expect(described_class.format_usd(1, places: 6)).to eq("$0.000001")
      expect(described_class.format_usd(1_500_000, places: 0)).to eq("$2")
      expect(described_class.format_usd(12_345_678_901_234_567, places: 6)).to eq("$12345678901.234567")
    end

    it "keeps the sign of a negative amount and rounds its magnitude" do
      expect(described_class.format_usd(-1_234_567)).to eq("-$1.23")
      expect(described_class.format_usd(-5_000)).to eq("-$0.01")
    end

    it "accepts zero to six places only" do
      expect { described_class.format_usd(1, places: 7) }.to raise_error(ArgumentError, /places/)
      expect { described_class.format_usd(1, places: -1) }.to raise_error(ArgumentError, /places/)
    end
  end
end

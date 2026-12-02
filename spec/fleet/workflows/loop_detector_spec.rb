# typed: false
# frozen_string_literal: true

require "fleet/workflows"

RSpec.describe Fleet::Workflows::LoopDetector do
  define_method(:fp) do |name, args = {}|
    described_class.fingerprint(Fleet::Contracts::ToolCall.new(id: "x", name: name, arguments: args))
  end

  describe ".fingerprint" do
    it "is stable under key order and nested structures" do
      a = fp("t", { "b" => [1, { "z" => 1, "y" => 2 }], "a" => "x" })
      b = fp("t", { "a" => "x", "b" => [1, { "y" => 2, "z" => 1 }] })
      expect(a).to eq(b)
      expect(a).to eq('t:{"a":"x","b":[1,{"y":2,"z":1}]}')
    end
  end

  describe ".detect" do
    it "returns nil for short or varied histories" do
      expect(described_class.detect([])).to be_nil
      expect(described_class.detect([fp("a"), fp("a")])).to be_nil
      expect(described_class.detect([fp("a"), fp("b"), fp("c"), fp("d"), fp("e")])).to be_nil
    end

    it "flags three identical calls in a row" do
      diag = described_class.detect([fp("b"), fp("a"), fp("a"), fp("a")])
      expect(diag).to include("3 times in a row")
    end

    it "flags a repeated cycle of length 2..4" do
      expect(described_class.detect([fp("a"), fp("b"), fp("a"), fp("b")])).to include("cycle of 2")
      seq = [fp("a"), fp("b"), fp("c"), fp("a"), fp("b"), fp("c")]
      expect(described_class.detect(seq)).to include("cycle of 3")
      seq4 = %w[a b c d a b c d].map { |n| fp(n) }
      expect(described_class.detect(seq4)).to include("cycle of 4")
      expect(described_class.detect(%w[a b c d a b c e].map { |n| fp(n) })).to be_nil
    end
  end
end

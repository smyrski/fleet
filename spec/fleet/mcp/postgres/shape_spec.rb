# typed: false
# frozen_string_literal: true

require "fleet/mcp/postgres/shape"

RSpec.describe Fleet::MCP::Postgres::Shape do
  it "prints rows in COPY text format, values exactly as given" do
    text = described_class.table(%w[id note amount], [["1", "a\tb\nc\\d\re", "1.10"], ["2", nil, "0.1"]])
    expect(text).to eq("id\tnote\tamount\n1\ta\\tb\\nc\\\\d\\re\t1.10\n2\t\\N\t0.1\n(2 rows)")
    expect(described_class.table(["x"], [["1"]], more: "at least 10000"))
      .to end_with("(1 row; at least 10000 more not shown: narrow the query or raise max_rows)")
  end

  it "cuts a long value" do
    cell = described_class.cell("é" * 2000)
    expect(cell).to end_with("...[4000 bytes]")
    expect(cell.bytesize).to be <= 2048 + 20
  end

  it "caps the answer at a line boundary" do
    text = (1..100).map { |i| "line #{i}" }.join("\n")
    capped = described_class.cap(text, 200)
    expect(capped.bytesize).to be <= 200
    expect(capped).to start_with("line 1\nline 2")
    expect(capped).to end_with("\n[truncated: #{text.bytesize} bytes total; narrow the query or lower max_rows]")
    expect(described_class.cap("short", 200)).to eq("short")
    expect(described_class.cap("x" * 300, 100)).to start_with("\n[truncated: 300 bytes")
  end

  it "reads an integer array" do
    expect(described_class.int_array("{12,345}")).to eq([12, 345])
    expect(described_class.int_array("{}")).to eq([])
    expect(described_class.int_array(nil)).to eq([])
  end
end

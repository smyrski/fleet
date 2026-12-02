# typed: false
# frozen_string_literal: true

require "fleet/sandbox/outputs"
require "support/sandbox_helpers"

RSpec.describe Fleet::Sandbox::Outputs do
  include SandboxHelpers

  subject(:outputs) { described_class.new(File.join(scratch, "outputs")) }

  it "returns small outputs inline without a ref" do
    stored = outputs.store("c1", "hello", 100)
    expect(stored.content).to eq("hello")
    expect(stored.total_bytes).to eq(5)
    expect(stored.content_ref).to be_nil
    expect(Dir.exist?(File.join(scratch, "outputs"))).to be(false)
  end

  it "caps large outputs, keeps the full copy and serves slices" do
    stored = outputs.store("c2", "abcdefghij" * 10, 25)
    expect(stored.content).to start_with("abcdefghijabcdefghijabcde\n\n[output truncated: showing 25 of 100 bytes")
    expect(stored.content_ref).to eq("sandbox:c2")
    expect(stored.total_bytes).to eq(100)

    slice = outputs.read_more("sandbox:c2", 90, 50)
    expect(slice.content).to eq("abcdefghij")
    expect(slice.eof).to be(true)
    expect(slice.to_h).to include("ref" => "sandbox:c2", "offset" => 90, "total_bytes" => 100)

    middle = outputs.read_more("sandbox:c2", 10, 5)
    expect(middle.content).to eq("abcde")
    expect(middle.eof).to be(false)

    past_end = outputs.read_more("sandbox:c2", 500, 5)
    expect(past_end.offset).to eq(100)
    expect(past_end.content).to eq("")
  end

  it "scrubs a cut that lands inside a multibyte character" do
    stored = outputs.store("c3", "é" * 10, 3)
    expect(stored.content).to start_with("é�")
  end

  it "rejects unknown refs and unsafe call ids" do
    expect { outputs.read_more("blob:x", 0, 1) }.to raise_error(ArgumentError, /unknown ref/)
    expect { outputs.read_more("sandbox:missing", 0, 1) }.to raise_error(ArgumentError, /no output kept/)
    expect { outputs.store("../etc", "x" * 10, 1) }.to raise_error(ArgumentError, /invalid call id/)
  end
end

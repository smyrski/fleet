# typed: false
# frozen_string_literal: true

require "json"
require "aws-eventstream"
require "fleet/testing/fake_llm"

RSpec.describe Fleet::Testing::FakeLLM::EventStream do
  it "encodes a message aws-eventstream decodes, CRCs and headers included" do
    bytes = described_class.encode("contentBlockDelta",
                                   { "contentBlockIndex" => 0, "delta" => { "text" => "héllo ✓" } })
    message, eof = Aws::EventStream::Decoder.new.decode_chunk(bytes)
    expect(eof).to be(true)
    expect(message.headers.transform_values(&:value)).to eq(":event-type" => "contentBlockDelta",
                                                            ":content-type" => "application/json",
                                                            ":message-type" => "event")
    expect(JSON.parse(message.payload.read)).to eq("contentBlockIndex" => 0, "delta" => { "text" => "héllo ✓" })
    expect(bytes.encoding).to eq(Encoding::BINARY)
    expect(bytes.unpack1("N")).to eq(bytes.bytesize)
  end

  it "decodes several messages split at arbitrary byte boundaries" do
    bytes = described_class.encode("messageStart", { "role" => "assistant" }) +
            described_class.encode("messageStop", { "stopReason" => "end_turn" })
    decoder = Aws::EventStream::Decoder.new
    types = []
    bytes.bytes.each_slice(7) do |slice|
      message, = decoder.decode_chunk(slice.pack("C*"))
      while message
        types << message.headers[":event-type"].value
        message, = decoder.decode_chunk
      end
    end
    expect(types).to eq(%w[messageStart messageStop])
  end
end

# typed: false
# frozen_string_literal: true

require "fleet/brain"

RSpec.describe Fleet::Brain::Codec do
  it "passes payloads through unchanged in both directions" do
    payload = Temporalio::Api::Common::V1::Payload.new(metadata: { "encoding" => "json/plain" }, data: "{}")
    codec = described_class.new
    expect(codec.encode([payload])).to eq([payload])
    expect(codec.decode([payload].each)).to eq([payload])
  end
end

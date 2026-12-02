# typed: false
# frozen_string_literal: true

require "fleet/gateway/ids"

RSpec.describe Fleet::Gateway::Ids do
  it "generates prefixed, unique identifiers" do
    expect(described_class.event_id).to match(/\Aevt_[0-9a-f-]{36}\z/)
    expect(described_class.run_id).to match(/\Arun_[0-9a-f]{24}\z/)
    expect(described_class.request_id).to match(/\A[0-9a-f-]{36}\z/)
    expect(described_class.run_id).not_to eq(described_class.run_id)
  end

  it "stamps ISO8601 UTC timestamps" do
    expect(described_class.now).to match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/)
    expect(described_class::CLOCK.call).to match(/Z\z/)
  end
end

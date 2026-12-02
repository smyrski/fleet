# typed: false
# frozen_string_literal: true

require "fleet/gateway/slack/approvers"

RSpec.describe Fleet::Gateway::Slack::Approvers do
  subject(:approvers) { described_class.new(client: client, ttl_ms: 1000, clock: -> { clock_ms }) }

  let(:client) { instance_double(Fleet::Control::Slack::Client) }
  let(:clock_ms) { 0 }

  before do
    allow(client).to receive(:usergroups).and_return([{ "id" => "S1", "handle" => "oncall", "users" => ["U1"] }])
  end

  it "admits listed user ids without asking Slack and refuses an empty list" do
    expect(approvers.member?("U9", ["U9", "@oncall"])).to be(true)
    expect(approvers.member?("U9", ["U8"])).to be(false)
    expect(approvers.member?("U9", [])).to be(false)
    expect(client).not_to have_received(:usergroups)
  end

  it "resolves group handles and caches membership for the TTL in milliseconds" do
    expect(approvers.member?("U1", ["@oncall"])).to be(true)
    expect(approvers.member?("U2", ["@oncall", "@unknown"])).to be(false)
    expect(client).to have_received(:usergroups).once
    approvers.instance_variable_set(:@fetched_at, -1001)
    expect(approvers.member?("U1", ["@oncall"])).to be(true)
    expect(client).to have_received(:usergroups).twice
  end

  it "defaults to the monotonic millisecond clock" do
    expect(described_class::MONOTONIC.call).to be_a(Integer)
    expect(described_class.new(client: client).member?("U1", ["@oncall"])).to be(true)
  end
end

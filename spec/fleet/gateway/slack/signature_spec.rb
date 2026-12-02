# typed: false
# frozen_string_literal: true

require "fleet/gateway/slack/signature"

RSpec.describe Fleet::Gateway::Slack::Signature do
  let(:now) { 1_730_000_000 }
  let(:body) { "token=x&text=hi" }
  let(:signature) { described_class.sign(secret: "s", timestamp: now.to_s, body: body) }

  define_method(:valid) do |**overrides|
    described_class.valid?(secret: "s", timestamp: now.to_s, signature: signature, body: body, now: now,
                           **overrides)
  end

  it "matches Slack's v0 HMAC-SHA256 over the timestamp and raw body" do
    expected = "v0=#{OpenSSL::HMAC.hexdigest('SHA256', 's', "v0:#{now}:#{body}")}"
    expect(signature).to eq(expected)
    expect(valid).to be(true)
    expect(valid(signature: " #{signature} ", now: now + 300)).to be(true)
  end

  it "refuses missing parts, tampering, other secrets, and replays outside five minutes" do
    expect(valid(secret: nil)).to be(false)
    expect(valid(secret: "")).to be(false)
    expect(valid(timestamp: nil)).to be(false)
    expect(valid(signature: nil)).to be(false)
    expect(valid(timestamp: "12a")).to be(false)
    expect(valid(body: "#{body}&x")).to be(false)
    expect(valid(secret: "other")).to be(false)
    expect(valid(now: now + 301)).to be(false)
    expect(valid(now: now - 301)).to be(false)
  end
end

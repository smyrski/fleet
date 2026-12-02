# typed: false
# frozen_string_literal: true

require "fleet/github_app/jwt"

RSpec.describe Fleet::GithubApp::Jwt do
  let(:key) { OpenSSL::PKey::RSA.new(2048) }
  let(:now_ms) { 1_800_000_000_000 }

  it "signs an RS256 token the app's public key verifies, backdated a minute and valid nine more" do
    token = described_class.encode(app_id: "12345", key: key, now_ms: now_ms)
    header = JSON.parse(Base64.urlsafe_decode64(token.split(".").first))
    expect(header).to eq("alg" => "RS256", "typ" => "JWT")
    claims = described_class.verify(token, public_key: key.public_key, now_ms: now_ms)
    expect(claims).to eq("iat" => 1_799_999_940, "exp" => 1_800_000_540, "iss" => "12345")
  end

  it "rejects another key's signature, an expired or future token, and garbage" do
    token = described_class.encode(app_id: "1", key: key, now_ms: now_ms)
    other = OpenSSL::PKey::RSA.new(2048).public_key
    expect(described_class.verify(token, public_key: other, now_ms: now_ms)).to be_nil
    expect(described_class.verify(token, public_key: key.public_key, now_ms: now_ms + 540_000)).to be_nil
    expect(described_class.verify(token, public_key: key.public_key, now_ms: now_ms - 61_000)).to be_nil
    expect(described_class.verify("a.b", public_key: key.public_key, now_ms: now_ms)).to be_nil
    expect(described_class.verify("a.b.!!", public_key: key.public_key, now_ms: now_ms)).to be_nil
    input = "#{described_class.encode64('{}')}.#{described_class.encode64('[1]')}"
    signed = "#{input}.#{described_class.encode64(key.sign(OpenSSL::Digest.new('SHA256'), input))}"
    expect(described_class.verify(signed, public_key: key.public_key, now_ms: now_ms)).to be_nil
    input = "#{described_class.encode64('{}')}.#{described_class.encode64('nope')}"
    signed = "#{input}.#{described_class.encode64(key.sign(OpenSSL::Digest.new('SHA256'), input))}"
    expect(described_class.verify(signed, public_key: key.public_key, now_ms: now_ms)).to be_nil
  end
end

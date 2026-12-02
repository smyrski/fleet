# typed: false
# frozen_string_literal: true

require "fleet/gateway/auth"

RSpec.describe Fleet::Gateway::Auth do
  subject(:auth) { described_class.new(secrets: { "api" => "s3cret", "generic" => "hook" }) }

  let(:body) { '{"x":1}' }

  define_method(:check) do |source, authorization: nil, signature: nil, methods: %i[bearer hmac]|
    auth.authorized?(source, authorization: authorization, signature: signature, body: body, methods: methods)
  end

  it "accepts a bearer token for the source, case-insensitively on the scheme" do
    expect(check("api", authorization: "Bearer s3cret")).to be(true)
    expect(check("api", authorization: "bearer s3cret ")).to be(true)
  end

  it "rejects wrong, malformed, or missing bearer tokens" do
    expect(check("api", authorization: "Bearer nope")).to be(false)
    expect(check("api", authorization: "Basic s3cret")).to be(false)
    expect(check("api", authorization: "Bearer")).to be(false)
    expect(check("api", authorization: "")).to be(false)
    expect(check("api")).to be(false)
  end

  it "accepts a valid HMAC signature over the raw body" do
    expect(check("generic", signature: described_class.sign(body, "hook"))).to be(true)
  end

  it "rejects bad, unprefixed, or wrong-key signatures" do
    expect(check("generic", signature: described_class.sign(body, "wrong"))).to be(false)
    expect(check("generic", signature: "md5=abc")).to be(false)
    expect(check("generic", signature: described_class.sign("other", "hook"))).to be(false)
  end

  it "honours the allowed methods" do
    expect(check("api", authorization: "Bearer s3cret", methods: [:hmac])).to be(false)
    expect(check("generic", signature: described_class.sign(body, "hook"), methods: [:bearer])).to be(false)
  end

  it "never authenticates a source without a configured secret" do
    expect(check("unknown", authorization: "Bearer s3cret")).to be(false)
  end

  it "reads the run from a per-run bearer token signed with the source's secret" do
    token = Fleet::AppaIdentity.run_token("hook", "run_1")
    expect(auth.run_from_bearer("generic", "bearer #{token}")).to eq("run_1")
    expect(auth.run_from_bearer("api", "Bearer #{token}")).to be_nil
    expect(auth.run_from_bearer("unknown", "Bearer #{token}")).to be_nil
    expect(auth.run_from_bearer("generic", "Basic #{token}")).to be_nil
    expect(auth.run_from_bearer("generic", "Bearer")).to be_nil
    expect(auth.run_from_bearer("generic", nil)).to be_nil
  end
end

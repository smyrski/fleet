# typed: false
# frozen_string_literal: true

require "spec_helper"
require "fleet/redaction"

RSpec.describe Fleet::Redaction do
  it "recognises secret-named keys but not counts or credential names" do
    %w[token api_key password Authorization detail.client_secret x-session-token passwd cookie].each do |key|
      expect(described_class.secret_key?(key)).to be(true), key
    end
    %w[gen_ai.usage.input_tokens credential tokens accessor kind token_count].each do |key|
      expect(described_class.secret_key?(key)).to be(false), key
    end
  end

  it "recognises secret-looking values" do
    secrets = ["sk-ant-#{'a' * 24}", "AKIA#{'A' * 16}", "ASIAFAKE000000000001", "ghp_#{'b' * 24}",
               "xoxb-e2e-not-a-token", "hvs.#{'c' * 24}", "-----BEGIN RSA PRIVATE KEY-----",
               "authorization: Bearer abcdefghij", "eyJhbGciOiJIUzI1.eyJzdWIiOiIxMjM0.sig"]
    secrets.each { |value| expect(described_class.secret_value?(value)).to be(true), value }
    %w[run_1 claude-sonnet-4-5 approval.decided k8s__restart].each do |value|
      expect(described_class.secret_value?(value)).to be(false), value
    end
  end

  it "scrubs nested hashes and arrays" do
    value = { "token" => "t", "nested" => [{ "note" => "xoxb-e2e-not-a-token" }, 3], "name" => "ok" }
    expect(described_class.scrub(value))
      .to eq({ "token" => "[redacted]", "nested" => [{ "note" => "[redacted]" }, 3], "name" => "ok" })
  end
end

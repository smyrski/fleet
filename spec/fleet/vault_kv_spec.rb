# typed: false
# frozen_string_literal: true

require "fleet/vault_kv"

RSpec.describe Fleet::VaultKv do
  it "takes <mount>/<path> as `vault kv get` does and reads the KV v2 data path" do
    expect(described_class.error("secret/fleet/notion/payments")).to be_nil
    expect(described_class.data_path("secret/fleet/notion/payments")).to eq("secret/data/fleet/notion/payments")
    expect(described_class.data_path("kv/x")).to eq("kv/data/x")
  end

  it "rejects a bare path, empty or odd segments, and API paths" do
    expect(described_class.error("notion")).to include("must be <mount>/<path>")
    expect(described_class.error("/secret/x")).to include("empty or invalid segment")
    expect(described_class.error("secret//x")).to include("empty or invalid segment")
    expect(described_class.error("secret/x/")).to include("empty or invalid segment")
    expect(described_class.error("secret/a b")).to include("empty or invalid segment")
    expect(described_class.error("secret/data/fleet/x")).to match(%r{API path; .*\(secret/fleet/x\)})
    expect(described_class.error("secret/metadata/x")).to include("API path")
    expect { described_class.data_path("notion") }.to raise_error(ArgumentError, /must be <mount>/)
  end
end

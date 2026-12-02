# typed: false
# frozen_string_literal: true

require "json"
require "fleet/tool_tokens"

RSpec.describe Fleet::ToolTokens do
  let(:client) { Vault::Client.new(address: "http://vault.test:8200", token: "s.control") }
  let(:records) { described_class.new(vault: client) }
  let(:base) { "http://vault.test:8200/v1/secret" }
  let(:token) { described_class::Token.new(token: "s.tool", accessor: "acc-tool") }

  it "writes, reads and deletes a run's record under the control plane's own KV path" do
    put = stub_request(:put, "#{base}/data/fleet/tool-tokens/run_1")
          .with(body: { data: { token: "s.tool", accessor: "acc-tool" } }.to_json).to_return(status: 204)
    records.put("run_1", token)
    expect(put).to have_been_requested

    stub_request(:get, "#{base}/data/fleet/tool-tokens/run_1")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                 body: { data: { data: { token: "s.tool", accessor: "acc-tool" } } }.to_json)
    read = records.get("run_1")
    expect([read&.token, read&.accessor]).to eq(%w[s.tool acc-tool])

    delete = stub_request(:delete, "#{base}/metadata/fleet/tool-tokens/run_1").to_return(status: 204)
    records.delete("run_1")
    expect(delete).to have_been_requested
  end

  it "reads nothing for a missing or empty record" do
    stub_request(:get, "#{base}/data/fleet/tool-tokens/gone").to_return(status: 404, body: "")
    expect(records.get("gone")).to be_nil
    stub_request(:get, "#{base}/data/fleet/tool-tokens/empty")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                 body: { data: { data: { accessor: "a" } } }.to_json)
    expect(records.get("empty")).to be_nil
  end

  it "refuses a path that is not <mount>/<path> and a run id that is not one segment" do
    expect { described_class.new(vault: client, path: "nomount") }.to raise_error(ArgumentError, /tool token records/)
    expect { records.get("run/../x") }.to raise_error(ArgumentError, /cannot be a Vault path segment/)
  end

  it "never prints the token" do
    expect(token.inspect).to include("acc-tool", "[REDACTED]")
    expect(token.to_s).not_to include("s.tool")
  end

  it "builds from the process's Vault environment, or not at all without one" do
    expect(described_class.from_env({})).to be_nil
    built = described_class.from_env({ "VAULT_ADDR" => "http://vault.test:8200", "VAULT_TOKEN" => "t",
                                       "FLEET_TOOL_TOKEN_RECORDS" => "kv/fleet/tools" })
    stub = stub_request(:delete, "http://vault.test:8200/v1/kv/metadata/fleet/tools/r").to_return(status: 204)
    built&.delete("r")
    expect(stub).to have_been_requested
    expect(described_class.from_env({ "VAULT_ADDR" => "http://v", "VAULT_TOKEN" => "t" })).to be_a(described_class)
  end
end

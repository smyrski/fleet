# typed: false
# frozen_string_literal: true

require "fleet/github_app/token_records"
require "support/fake_vault_kv"

RSpec.describe Fleet::GithubApp::TokenRecords do
  subject(:records) { described_class.new(vault: vault, api: api, path: "secret/fleet/github-tokens") }

  let(:vault) { Vault::Client.new(address: "http://vault.test:8200", token: "s.control") }
  let(:api) { instance_double(Fleet::GithubApp::Api, revoke: true) }
  let(:kv) { FakeVaultKv.new }
  let(:base) { "http://vault.test:8200/v1/secret" }

  define_method(:token) do |value|
    Fleet::GithubApp::Api::Token.new(token: value, expires_at: "2026-11-08T13:00:00Z", permissions: {},
                                     repositories: [])
  end

  before { stub_request(:any, /vault\.test/).to_rack(kv) }

  it "records a token under the run and credential with the control token, and reads it back" do
    expect(records.put("run_1", "gh", token("ghs_1"))).to be(true)
    expect(kv.get("fleet/github-tokens/run_1/gh")).to eq("token" => "ghs_1", "expires_at" => "2026-11-08T13:00:00Z")
    expect(a_request(:put, "#{base}/data/fleet/github-tokens/run_1/gh")
      .with(headers: { "X-Vault-Token" => "s.control" })).to have_been_made
    record = records.get("run_1", "gh")
    expect([record.token, record.expires_at, record.version]).to eq(["ghs_1", "2026-11-08T13:00:00Z", 1])
    expect(record.inspect).not_to include("ghs_1")
    expect(record.to_s).to include("[REDACTED]")
    expect(records.get("run_1", "none")).to be_nil
  end

  it "records only over the version it read, so racing mints cannot overwrite each other" do
    expect(records.put("run_1", "gh", token("ghs_1"))).to be(true)
    expect(records.put("run_1", "gh", token("ghs_2"))).to be(false)
    expect(records.put("run_1", "gh", token("ghs_3"), version: 1)).to be(true)
    expect(records.get("run_1", "gh").token).to eq("ghs_3")
    stub_request(:put, %r{run_1/other}).to_return(status: 400, body: { errors: ["bad request"] }.to_json,
                                                  headers: { "Content-Type" => "application/json" })
    expect { records.put("run_1", "other", token("x")) }.to raise_error(Vault::HTTPClientError)
  end

  it "marks the run revoking before it revokes every recorded token at GitHub and deletes the records" do
    records.put("run_1", "gh", token("ghs_1"))
    records.put("run_1", "gh-rw", token("ghs_2"))
    kv.put("fleet/github-tokens/run_1/empty", { "expires_at" => "x" })
    expect(records.revoking?("run_1")).to be(false)
    expect(records.revoke_run("run_1")).to eq(3)
    expect(api).to have_received(:revoke).with("ghs_1")
    expect(api).to have_received(:revoke).with("ghs_2")
    expect(api).to have_received(:revoke).twice
    expect(kv.keys).to eq(["fleet/github-tokens/run_1"])
    expect(records.revoking?("run_1")).to be(true)
    records.reopen("run_1")
    expect(records.revoking?("run_1")).to be(false)
  end

  it "has nothing to revoke for a run without records, skips a record that vanished, and deletes one record" do
    expect(records.revoke_run("run_2")).to eq(0)
    records.put("run_3", "gh", token("ghs_3"))
    records.delete("run_3", "gh")
    expect(records.get("run_3", "gh")).to be_nil
    kv.put("fleet/github-tokens/run_1/gone", { "token" => "t" })
    stub_request(:get, "#{base}/data/fleet/github-tokens/run_1/gone").to_return(status: 404, body: "")
    expect(records.revoke_run("run_1")).to eq(1)
    expect(api).not_to have_received(:revoke)
  end

  it "refuses an invalid records path and path segments a run id or credential could abuse" do
    expect { described_class.new(vault: vault, api: api, path: "nomount") }
      .to raise_error(ArgumentError, /GitHub token records kv path "nomount"/)
    expect { records.get("../x", "gh") }.to raise_error(ArgumentError, /cannot be a Vault path segment/)
  end
end

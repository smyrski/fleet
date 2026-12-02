# typed: false
# frozen_string_literal: true

require "rack"
require "fleet/github_app"
require "fleet/testing/fake_github"
require "support/factories"

RSpec.describe Fleet::GithubApp::Broker do
  subject(:broker) do
    described_class.new(config: config, vault_address: "http://vault.test:8200", vault: vault, store: store,
                        api: api, records: records, clock_ms: -> { now })
  end

  let(:now) { Time.now.to_i * 1000 }
  let(:key) { OpenSSL::PKey::RSA.new(2048) }
  let(:fake) { Fleet::Testing::FakeGithub::App.new(public_key: key.public_key, app_id: "42", installations: { "org" => 7 }) }
  let(:config) { Fleet::GithubApp::Config.new(app_id: "42", key_path: "secret/fleet/github-app", host: "github.com") }
  let(:vault) { Vault::Client.new(address: "http://vault.test:8200", token: "s.control") }
  let(:api) { Fleet::GithubApp::Api.new(url: "https://api.github.test") }
  let(:records) { instance_double(Fleet::GithubApp::TokenRecords, get: nil, put: true, revoking?: false, delete: nil) }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:github) do
    Fleet::Contracts::CredentialSpec.new(name: "gh", engine: "github", repos: %w[org/api org/web],
                                         permissions: { "contents" => "read", "pull_requests" => "write" })
  end
  let(:plan) do
    unbound = Fleet::Contracts::CredentialSpec.new(name: "gh-unbound", engine: "github", repos: ["org/api"])
    Factories.run_plan(credentials: [github, unbound],
                       mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "scripts", transport: "streamable",
                                                                         credentials: ["gh"])])
  end

  define_method(:stub_lookup) do |token, meta, status: 200|
    stub_request(:get, "http://vault.test:8200/v1/auth/token/lookup-self")
      .with(headers: { "X-Vault-Token" => token })
      .to_return(status: status, headers: { "Content-Type" => "application/json" },
                 body: { data: { meta: meta } }.to_json)
  end

  before do
    stub_request(:any, /api\.github\.test/).to_rack(fake)
    stub_lookup("s.run", { run_id: "run_1", team: "payments" })
    stub_request(:get, "http://vault.test:8200/v1/secret/data/fleet/github-app")
      .with(headers: { "X-Vault-Token" => "s.control" })
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                 body: { data: { data: { private_key: key.to_pem } } }.to_json)
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                   bundle_uri: "file:///b", plan: plan, created_at: "x"
                                 ))
    store.create_run(Factories.run_record(run_id: "run_1", bundle_hash: "sha256:abc", status: "running"))
  end

  it "mints a token scoped to the credential's repos and permissions from the plan, and records it" do
    issued = broker.issue(run_token: "s.run", credential: "gh")
    expect(issued.host).to eq("github.com")
    expect(issued.ttl_seconds).to be_between(3500, 3600)
    expect(issued.inspect).not_to include(issued.token)
    expect(issued.to_s).to include("[REDACTED]")
    expect(fake.tokens).to contain_exactly(include("installation_id" => 7, "repositories" => %w[api web],
                                                   "permissions" => github.permissions,
                                                   "sha256" => Digest::SHA256.hexdigest(issued.token)))
    expect(records).to have_received(:put).with("run_1", "gh", having_attributes(token: issued.token), version: 0)
  end

  it "hands out the recorded token while it has time left, and replaces one about to expire" do
    fresh = Fleet::GithubApp::TokenRecords::Record.new(token: "ghs_old",
                                                       expires_at: Time.at((now / 1000) + 1200).utc.iso8601)
    allow(records).to receive(:get).and_return(fresh)
    expect(broker.issue(run_token: "s.run", credential: "gh").token).to eq("ghs_old")
    expect(fake.tokens).to eq([])
    stale = Fleet::GithubApp::TokenRecords::Record.new(token: "ghs_old",
                                                       expires_at: Time.at((now / 1000) + 300).utc.iso8601)
    allow(records).to receive(:get).and_return(stale)
    allow(api).to receive(:revoke).and_call_original
    expect(broker.issue(run_token: "s.run", credential: "gh").token).not_to eq("ghs_old")
    expect(api).to have_received(:revoke).with("ghs_old")
    garbled = Fleet::GithubApp::TokenRecords::Record.new(token: "ghs_g", expires_at: "not a time")
    allow(records).to receive(:get).and_return(garbled)
    expect(broker.issue(run_token: "s.run", credential: "gh").token).not_to eq("ghs_g")
  end

  it "authenticates the run by its own token lookup" do
    unauthenticated = described_class::Unauthenticated
    expect { broker.issue(run_token: "", credential: "gh") }.to raise_error(unauthenticated, "no run token")
    stub_lookup("s.dead", nil, status: 403)
    expect { broker.issue(run_token: "s.dead", credential: "gh") }.to raise_error(unauthenticated, /not valid/)
    stub_lookup("s.other", nil)
    expect { broker.issue(run_token: "s.other", credential: "gh") }.to raise_error(unauthenticated, /not issued/)
  end

  it "denies runs that are gone or closed and credentials the plan does not bind" do
    denied = described_class::Denied
    expect { broker.issue(run_token: "s.run", credential: "gh-unbound") }
      .to raise_error(denied,
                      "run run_1 has no github credential gh-unbound bound to a server or script the sandbox opens")
    expect { broker.issue(run_token: "s.run", credential: "nope") }.to raise_error(denied, /no github credential nope/)
    store.update_run("run_1", { status: "succeeded" })
    expect { broker.issue(run_token: "s.run", credential: "gh") }.to raise_error(denied, "run run_1 is not open")
    store.create_run(Factories.run_record(run_id: "run_2", bundle_hash: "sha256:gone", status: "running"))
    stub_lookup("s.r2", { run_id: "run_2" })
    expect { broker.issue(run_token: "s.r2", credential: "gh") }.to raise_error(denied, /has no deployed plan/)
    stub_lookup("s.r3", { run_id: "run_3" })
    expect { broker.issue(run_token: "s.r3", credential: "gh") }.to raise_error(denied, "run run_3 is not open")
  end

  it "revokes and refuses a token GitHub scoped differently than asked" do
    narrow = Fleet::GithubApp::Api::Token.new(token: "ghs_wide", expires_at: "2030-01-01T00:00:00Z",
                                              permissions: { "contents" => "write" }, repositories: %w[api web])
    allow(api).to receive_messages(create_token: narrow, revoke: true)
    expect { broker.issue(run_token: "s.run", credential: "gh") }
      .to raise_error(described_class::Denied, /scoped the token for gh differently/)
    expect(api).to have_received(:revoke).with("ghs_wide")
    expect(records).not_to have_received(:put)
  end

  it "accepts the metadata:read GitHub adds to every token, and nothing else extra" do
    granted = Fleet::GithubApp::Api::Token.new(token: "ghs_m", expires_at: "2030-01-01T00:00:00Z",
                                               permissions: github.permissions.merge("metadata" => "read"),
                                               repositories: %w[api web])
    allow(api).to receive(:create_token).and_return(granted)
    expect(broker.issue(run_token: "s.run", credential: "gh").token).to eq("ghs_m")
    write_meta = Fleet::GithubApp::Api::Token.new(token: "ghs_w", expires_at: "2030-01-01T00:00:00Z",
                                                  permissions: github.permissions.merge("metadata" => "write"),
                                                  repositories: %w[api web])
    allow(api).to receive_messages(create_token: write_meta, revoke: true)
    expect { broker.issue(run_token: "s.run", credential: "gh") }.to raise_error(described_class::Denied)
  end

  describe "#issue_for_service" do
    let(:plan) do
      Factories.run_plan(credentials: [github],
                         mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "github", transport: "streamable",
                                                                           service: true, credentials: ["gh"])])
    end

    it "mints for the tool service without a run token: read-only for a read, recorded apart" do
      read = broker.issue_for_service(run_id: "run_1", credential: "gh", read_only: true)
      write = broker.issue_for_service(run_id: "run_1", credential: "gh", read_only: false)
      expect(fake.tokens.map { |t| t["permissions"] })
        .to eq([{ "contents" => "read", "pull_requests" => "read" }, github.permissions])
      expect(records).to have_received(:put).with("run_1", "gh.read", having_attributes(token: read.token), version: 0)
      expect(records).to have_received(:put).with("run_1", "gh", having_attributes(token: write.token), version: 0)
    end

    it "denies a credential bound only to a server the sandbox opens, and the sandbox a service's credential" do
      expect { broker.issue(run_token: "s.run", credential: "gh") }
        .to raise_error(described_class::Denied, /bound to a server or script the sandbox opens/)
      scripts = Fleet::Contracts::McpServerSpec.new(name: "scripts", transport: "streamable", credentials: ["gh"])
      store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                     team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:sbx",
                                     bundle_uri: "file:///b", created_at: "x",
                                     plan: Factories.run_plan(credentials: [github], mcp_servers: [scripts])
                                   ))
      store.create_run(Factories.run_record(run_id: "run_s", bundle_hash: "sha256:sbx", status: "running"))
      expect { broker.issue_for_service(run_id: "run_s", credential: "gh", read_only: true) }
        .to raise_error(described_class::Denied,
                        "run run_s has no github credential gh bound to a platform tool service")
    end
  end

  it "narrows permissions to reading" do
    expect(described_class.read_only({ "contents" => "write", "workflows" => "write", "issues" => "read" }))
      .to eq({ "contents" => "read", "issues" => "read" })
    expect(described_class.read_only({ "workflows" => "write" })).to eq({ "metadata" => "read" })
  end

  it "revokes a fresh token when the run is gone by the time it is recorded" do
    allow(store).to receive(:get_run).and_call_original
    allow(store).to receive(:get_run).with("run_1").and_return(store.get_run("run_1"), nil)
    allow(api).to receive(:revoke).and_call_original
    expect { broker.issue(run_token: "s.run", credential: "gh") }
      .to raise_error(described_class::Denied, /ended while its GitHub token was minted/)
    expect(records).to have_received(:delete).with("run_1", "gh")
    expect(fake.tokens).to all(include("revoked" => true))
  end

  it "runs on the wall clock by default" do
    wall = described_class.new(config: config, vault_address: "http://vault.test:8200", vault: vault, store: store,
                               api: api, records: records)
    expect(wall.issue(run_token: "s.run", credential: "gh").ttl_seconds).to be_between(3500, 3600)
  end

  it "fails without the app's private key" do
    stub_request(:get, "http://vault.test:8200/v1/secret/data/fleet/github-app").to_return(status: 404, body: "")
    expect { broker.issue(run_token: "s.run", credential: "gh") }
      .to raise_error(described_class::Error, "no GitHub App private key at secret/fleet/github-app")
  end
end

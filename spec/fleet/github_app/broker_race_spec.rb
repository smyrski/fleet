# typed: false
# frozen_string_literal: true

require "rack"
require "fleet/github_app"
require "fleet/testing/fake_github"
require "support/factories"
require "support/fake_vault_kv"

# The broker against the run's teardown (TokenRecords explains the protocol): a mint in
# flight at GitHub while `revoke_run` sweeps must not leave a live token behind, on either
# path (the sandbox's `issue` and the tool service's `issue_for_service`). Real TokenRecords
# on an in-memory KV v2, the fake GitHub API, and latches that hold a call at a chosen step.
RSpec.describe Fleet::GithubApp::Broker do
  subject(:broker) do
    described_class.new(config: Fleet::GithubApp::Config.new(app_id: "42", key_path: "secret/fleet/github-app"),
                        vault_address: "http://vault.test:8200", vault: vault, store: store, api: api,
                        records: records, clock_ms: -> { Time.now.to_i * 1000 })
  end

  let(:key) { OpenSSL::PKey::RSA.new(2048) }
  let(:fake) do
    Fleet::Testing::FakeGithub::App.new(public_key: key.public_key, app_id: "42", installations: { "org" => 7 })
  end
  let(:vault) { Vault::Client.new(address: "http://vault.test:8200", token: "s.control") }
  let(:api) { Fleet::GithubApp::Api.new(url: "https://api.github.test") }
  let(:records) { Fleet::GithubApp::TokenRecords.new(vault: vault, api: api, path: "secret/fleet/github-tokens") }
  let(:kv) { FakeVaultKv.new }
  let(:store) { Fleet::Registry::MemoryStore.new }
  # GitHub's token endpoint says a request arrived, then holds it until released.
  let(:arrived) { Queue.new }
  let(:release) { Queue.new }

  define_method(:plan) do
    c = Fleet::Contracts
    github = c::CredentialSpec.new(name: "gh", engine: "github", repos: %w[org/api],
                                   permissions: { "contents" => "write" })
    Factories.run_plan(credentials: [github],
                       mcp_servers: [c::McpServerSpec.new(name: "scripts", transport: "streamable",
                                                          credentials: ["gh"]),
                                     c::McpServerSpec.new(name: "github", transport: "streamable", service: true,
                                                          credentials: ["gh"])])
  end

  define_method(:latched) do
    lambda do |env|
      if env["PATH_INFO"].to_s.end_with?("/access_tokens")
        arrived << true
        release.pop
      end
      fake.call(env)
    end
  end

  before do
    stub_request(:any, /api\.github\.test/).to_rack(latched)
    stub_request(:any, /vault\.test/).to_rack(kv)
    kv.put("fleet/github-app", { "private_key" => key.to_pem })
    stub_request(:get, "http://vault.test:8200/v1/auth/token/lookup-self")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                 body: { data: { meta: { run_id: "run_1" } } }.to_json)
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                   bundle_uri: "file:///b", plan: plan, created_at: "x"
                                 ))
    store.create_run(Factories.run_record(run_id: "run_1", bundle_hash: "sha256:abc", status: "running"))
  end

  paths = {
    "the sandbox's issue" => ->(b) { b.issue(run_token: "s.run", credential: "gh") },
    "the tool service's issue_for_service" => lambda do |b|
      b.issue_for_service(run_id: "run_1", credential: "gh", read_only: false)
    end
  }

  paths.each do |name, issue|
    describe name do
      it "revokes a token minted while the teardown swept, and refuses the call" do
        call = Thread.new { issue.call(broker) }
        arrived.pop # the mint is at GitHub
        expect(records.revoke_run("run_1")).to eq(0) # nothing recorded yet: the sweep misses it
        release << true
        expect { call.value }.to raise_error(described_class::Denied, /ended while its GitHub token was minted/)
        expect(fake.tokens.size).to eq(1)
        expect(fake.tokens).to all(include("revoked" => true))
        expect(kv.keys).not_to include("fleet/github-tokens/run_1/gh")
      end

      it "leaves a token recorded before the sweep to the sweep" do
        release << true
        reads = Queue.new
        resume = Queue.new
        kv.before("GET", %r{\Adata/fleet/github-tokens/run_1\z}) do
          next unless Thread.current[:minting]

          reads << true
          resume.pop
        end
        call = Thread.new do
          Thread.current[:minting] = true
          issue.call(broker)
        end
        reads.pop # the ending check, before the mint
        resume << true
        reads.pop # the settle check: the token is recorded
        expect(records.revoke_run("run_1")).to eq(1)
        expect(fake.tokens).to all(include("revoked" => true))
        resume << true
        expect { call.value }.to raise_error(described_class::Denied, /ended while/)
      end

      it "mints nothing once the teardown has begun, and again after the run is reopened" do
        records.revoke_run("run_1")
        expect { issue.call(broker) }.to raise_error(described_class::Denied, /is ending/)
        expect(fake.tokens).to eq([])
        records.reopen("run_1")
        release << true
        expect(issue.call(broker).token).to start_with("ghs_fake")
      end
    end
  end

  it "revokes a token minted while the run closed" do
    call = Thread.new { broker.issue_for_service(run_id: "run_1", credential: "gh", read_only: false) }
    arrived.pop
    store.update_run("run_1", { status: "succeeded" })
    release << true
    expect { call.value }.to raise_error(described_class::Denied, /ended while/)
    expect(fake.tokens).to all(include("revoked" => true))
  end

  it "hands out the token a concurrent mint recorded first, revoking its own" do
    first = Thread.new { broker.issue_for_service(run_id: "run_1", credential: "gh", read_only: false) }
    arrived.pop
    second = Thread.new { broker.issue_for_service(run_id: "run_1", credential: "gh", read_only: false) }
    arrived.pop
    2.times { release << true }
    tokens = [first.value.token, second.value.token]
    expect(tokens.uniq.size).to eq(1)
    expect(fake.tokens.map { |t| t["revoked"] }).to contain_exactly(true, false)
    expect(records.get("run_1", "gh").token).to eq(tokens.first)
  end

  it "asks to try again when the concurrent record vanished" do
    release << true
    allow(records).to receive(:put).and_return(false)
    expect { broker.issue_for_service(run_id: "run_1", credential: "gh", read_only: false) }
      .to raise_error(described_class::Error, /another call replaced the GitHub token for gh; try again/)
    expect(fake.tokens).to all(include("revoked" => true))
  end
end

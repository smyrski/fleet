# typed: false
# frozen_string_literal: true

require "json"
require "fleet/mcp/service_credentials"

RSpec.describe Fleet::MCP::ServiceCredentials do
  let(:vault) { "http://vault.test:8200" }
  let(:records) { Fleet::ToolTokens.new(vault: Vault::Client.new(address: vault, token: "s.control")) }
  let(:now) { { ms: 0 } }
  let(:credentials) { described_class.new(tool_tokens: records, vault_address: vault, clock_ms: -> { now[:ms] }) }
  let(:json) { { "Content-Type" => "application/json" } }

  define_method(:spec) do |name, engine, **fields|
    Fleet::Contracts::CredentialSpec.new(name: name, engine: engine, **fields)
  end

  define_method(:tool_token) do |run_id = "run_1", token: "s.tool"|
    stub_request(:get, "#{vault}/v1/secret/data/fleet/tool-tokens/#{run_id}")
      .with(headers: { "X-Vault-Token" => "s.control" })
      .to_return(status: 200, headers: json, body: { data: { data: { token: token, accessor: "acc" } } }.to_json)
  end

  define_method(:lease_reply) do |data, lease_duration: 0|
    { status: 200, headers: json, body: { lease_id: "lease/1", lease_duration: lease_duration, data: data }.to_json }
  end

  before { tool_token }

  it "leases a kubernetes token in the credential's namespace with the run's tool token" do
    k8s = spec("k8s-ro", "kubernetes", role: "pay-ro", namespace: "payments", ttl_seconds: 600)
    write = stub_request(:put, "#{vault}/v1/kubernetes/creds/pay-ro")
            .with(headers: { "X-Vault-Token" => "s.tool" },
                  body: { kubernetes_namespace: "payments", ttl: "600s" }.to_json)
            .to_return(lease_reply({ service_account_token: "sa-token" }))
    lease = credentials.lease("run_1", k8s)
    expect(write).to have_been_requested
    expect([lease.value, lease.fields["namespace"], lease.lease_id]).to eq(%w[sa-token payments lease/1])
    expect(lease.inspect).not_to include("sa-token")
    expect(lease.to_s).to include("k8s-ro")
    stub_request(:put, "#{vault}/v1/kubernetes/creds/pay-ro").to_return(lease_reply({ other: 1 }))
    stub_request(:get, "#{vault}/v1/secret/data/fleet/tool-tokens/run_2").to_return(status: 404, body: "")
    expect { credentials.lease("run_2", k8s) }.to raise_error(described_class::Error, /run run_2 has no tool token/)
    tool_token("run_3")
    expect { credentials.lease("run_3", k8s) }.to raise_error(described_class::Error, /no service_account_token/)
  end

  it "leases STS keys for aws and refuses keys that are not STS" do
    aws = spec("aws-ro", "aws", role: "reader", region: "eu-west-1", ttl_seconds: 900)
    stub_request(:put, "#{vault}/v1/aws/creds/reader").with(body: { ttl: "900s" }.to_json)
                                                      .to_return(lease_reply({ access_key: "ASIA", secret_key: "s",
                                                                               security_token: "st" }))
    lease = credentials.lease("run_1", aws)
    expect(lease.fields).to eq("access_key_id" => "ASIA", "secret_access_key" => "s", "session_token" => "st",
                               "region" => "eu-west-1")
    expect { lease.value }.to raise_error(described_class::Error, /leases several values/)
    plain = spec("aws-x", "aws", role: "x")
    stub_request(:put, "#{vault}/v1/aws/creds/x").to_return(lease_reply({ access_key: "AKIA", session_token: "t" }))
    expect(credentials.lease("run_1", plain).fields.keys).not_to include("region")
    iam = spec("aws-iam", "aws", role: "iam")
    stub_request(:put, "#{vault}/v1/aws/creds/iam").to_return(lease_reply({ access_key: "AKIA" }))
    expect { credentials.lease("run_1", iam) }.to raise_error(described_class::Error, /not STS/)
  end

  it "leases a database user and builds its URL from the credential's target" do
    db = spec("pg", "database", role: "pay-ro", target: "postgres://db.internal/pay?sslmode=require")
    stub_request(:get, "#{vault}/v1/database/creds/pay-ro").to_return(lease_reply({ username: "v-1", password: "p w" }))
    lease = credentials.lease("run_1", db)
    expect(lease.value).to eq("postgresql://v-1:p+w@db.internal:5432/pay?sslmode=require")
    expect(lease.fields.slice("username", "password")).to eq("username" => "v-1", "password" => "p w")
    ported = spec("pg2", "database", role: "pay-ro", target: "postgres://db.internal:6543/pay")
    expect(credentials.lease("run_1", ported).value).to eq("postgresql://v-1:p+w@db.internal:6543/pay")
    expect { credentials.lease("run_1", spec("pg3", "database", role: "r")) }
      .to raise_error(described_class::Error, /needs a target/)
    stub_request(:get, "#{vault}/v1/database/creds/nouser").to_return(lease_reply({ password: "x" }))
    expect { credentials.lease("run_1", spec("pg4", "database", role: "nouser", target: "postgres://h/d")) }
      .to raise_error(described_class::Error, /no username/)
  end

  it "reads a kv secret and picks the value by the credential's inject map or its only key" do
    stub_request(:get, "#{vault}/v1/secret/data/fleet/loki").to_return(lease_reply({ data: { token: "loki-secret" } }))
    loki = credentials.lease("run_1", spec("loki", "kv", path: "secret/fleet/loki"))
    expect([loki.value("LOKI_TOKEN"), loki.value]).to eq(%w[loki-secret loki-secret])
    stub_request(:get, "#{vault}/v1/secret/data/fleet/two").to_return(lease_reply({ data: { a: "1", b: "2" } }))
    two = credentials.lease("run_1", spec("two", "kv", path: "secret/fleet/two", inject: { "B_VAR" => "b" }))
    expect(two.value("B_VAR")).to eq("2")
    expect { two.value("OTHER") }.to raise_error(described_class::Error, /has 2 keys; map OTHER/)
    expect { two.value }.to raise_error(described_class::Error, /map the value/)
    missing = credentials.lease("run_1", spec("m", "kv", path: "secret/fleet/two", inject: { "V" => "zz" }))
    expect { missing.value("V") }.to raise_error(described_class::Error, /no key "zz"/)
    stub_request(:get, "#{vault}/v1/secret/data/fleet/empty").to_return(lease_reply(nil))
    expect(credentials.lease("run_1", spec("e", "kv", path: "secret/fleet/empty")).fields).to eq({})
    expect { credentials.lease("run_1", spec("k", "kv")) }.to raise_error(described_class::Error, /needs a path/)
    expect { credentials.lease("run_1", spec("k", "kv", path: "nomount")) }
      .to raise_error(described_class::Error, /kv credential k: kv path "nomount" must be/)
  end

  it "wraps Vault errors without the body, and refuses engines it cannot lease" do
    stub_request(:get, "#{vault}/v1/secret/data/fleet/x").to_return(status: 403, body: "denied secret-ish")
    expect do
      credentials.lease("run_1", spec("x", "kv", path: "secret/fleet/x"))
    end.to raise_error(described_class::Error) { |e|
             expect(e.message).to include("HTTP 403")
             expect(e.message).not_to include("secret-ish")
           }
    expect { credentials.lease("run_1", spec("ca", "pki")) }
      .to raise_error(described_class::Error, /pki credential ca cannot be leased by a platform tool service yet/)
  end

  describe "github credentials" do
    let(:broker) { instance_double(Fleet::GithubApp::Broker) }
    let(:credentials) do
      described_class.new(tool_tokens: records, vault_address: vault, github: broker, clock_ms: -> { now[:ms] })
    end
    let(:gh) { spec("gh", "github", repos: ["acme/api"], permissions: { "contents" => "write" }) }

    define_method(:issued) do |token, ttl_seconds: 3600|
      Fleet::GithubApp::Broker::Issued.new(token: token, expires_at: "2026-11-13T13:00:00Z",
                                           ttl_seconds: ttl_seconds, host: "github.com")
    end

    it "mints through the broker, read-only for a read call, and keeps each until shortly before it ends" do
      allow(broker).to receive(:issue_for_service).with(run_id: "run_1", credential: "gh", read_only: true)
                                                  .and_return(issued("ghs_ro"))
      allow(broker).to receive(:issue_for_service).with(run_id: "run_1", credential: "gh", read_only: false)
                                                  .and_return(issued("ghs_rw"), issued("ghs_rw2"))
      read = credentials.lease("run_1", gh, read_only: true)
      expect([read.value, read.engine, read.fields["host"],
              read.ttl_ms]).to eq(["ghs_ro", "github", "github.com", 3_600_000])
      expect(read.inspect).not_to include("ghs_ro")
      expect(credentials.lease("run_1", gh).value).to eq("ghs_rw")
      expect(credentials.lease("run_1", gh, read_only: true).value).to eq("ghs_ro")
      now[:ms] = 3_540_000
      expect(credentials.lease("run_1", gh).value).to eq("ghs_rw2")
      expect(broker).to have_received(:issue_for_service).with(run_id: "run_1", credential: "gh", read_only: true).once
    end

    it "ignores read_only for other engines" do
      stub_request(:get, "#{vault}/v1/secret/data/fleet/k").to_return(lease_reply({ data: { token: "t" } }))
      expect(credentials.lease("run_1", spec("k", "kv", path: "secret/fleet/k"), read_only: true).value).to eq("t")
    end

    it "names the credential when the broker refuses, and needs a broker" do
      allow(broker).to receive(:issue_for_service).and_raise(Fleet::GithubApp::Broker::Denied, "run run_1 is not open")
      expect do
        credentials.lease("run_1", gh)
      end.to raise_error(described_class::Error, "github credential gh: run run_1 is not open")
      allow(broker).to receive(:issue_for_service).and_raise(Fleet::GithubApp::Api::Error,
                                                             "GitHub failed with HTTP 500")
      expect { credentials.lease("run_1", gh) }.to raise_error(described_class::Error, /HTTP 500/)
      plain = described_class.new(tool_tokens: records, vault_address: vault)
      expect { plain.lease("run_1", gh) }
        .to raise_error(described_class::Error,
                        "github credential gh needs the GitHub App broker (FLEET_GITHUB_APP_ID)")
    end
  end

  it "reads the monotonic clock by default" do
    stub_request(:get, "#{vault}/v1/secret/data/fleet/c").to_return(lease_reply({ data: { token: "t" } },
                                                                                lease_duration: 600))
    default = described_class.new(tool_tokens: records, vault_address: vault)
    expect(default.lease("run_1", spec("c", "kv", path: "secret/fleet/c")).value).to eq("t")
  end

  it "keeps a lease until shortly before it ends, then leases again, and drops due leases" do
    lease = stub_request(:get, "#{vault}/v1/secret/data/fleet/l")
            .to_return(lease_reply({ data: { token: "t" } }, lease_duration: 600))
    kv = spec("l", "kv", path: "secret/fleet/l")
    credentials.lease("run_1", kv)
    now[:ms] = 539_999
    credentials.lease("run_1", kv)
    expect(lease).to have_been_requested.once
    now[:ms] = 540_000
    credentials.lease("run_1", kv)
    expect(lease).to have_been_requested.twice
    short = stub_request(:get, "#{vault}/v1/secret/data/fleet/s")
            .to_return(lease_reply({ data: { token: "t" } }, lease_duration: 10))
    credentials.lease("run_1", spec("s", "kv", path: "secret/fleet/s"))
    now[:ms] += 5_000
    credentials.lease("run_1", spec("s", "kv", path: "secret/fleet/s"))
    expect(short).to have_been_requested.twice
  end
end

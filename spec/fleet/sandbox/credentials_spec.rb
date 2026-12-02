# typed: false
# frozen_string_literal: true

require "yaml"
require "fleet/sandbox/credentials"
require "support/sandbox_helpers"

RSpec.describe Fleet::Sandbox::Credentials do
  include SandboxHelpers

  let(:env) { { "VAULT_ADDR" => "http://vault.test:8200", "VAULT_TOKEN" => "hvs.run" } }
  let(:creds_dir) { File.join(scratch, "creds") }
  let(:credentials) { described_class.from_env(env: env, dir: creds_dir) }
  let(:error) { described_class::Error }

  it "requires VAULT_ADDR and VAULT_TOKEN" do
    expect { described_class.from_env(env: {}) }.to raise_error(error, /VAULT_ADDR/)
  end

  describe "kubernetes" do
    it "writes a kubeconfig from the lease and returns KUBECONFIG" do
      stub = stub_vault_write("kubernetes/creds/triage", { service_account_token: "sa-token",
                                                           service_account_namespace: "pay" })
      rendered = credentials.render(credential_spec)
      path = rendered.env.fetch("KUBECONFIG")
      expect(path).to eq(File.join(creds_dir, "k8s.kubeconfig"))
      expect(rendered.files).to eq("kubeconfig" => path)
      expect(rendered.lease_id).to eq("lease/1")
      expect(stub.with(body: { kubernetes_namespace: "payments", ttl: "1800s" }.to_json)).to have_been_requested
      config = YAML.safe_load_file(path)
      expect(config["users"].first["user"]["token"]).to eq("sa-token")
      expect(config["contexts"].first["context"]["namespace"]).to eq("pay")
      expect(config["clusters"].first["cluster"]).to eq("server" => "https://kubernetes.default.svc")
      expect(format("%o", File.stat(path).mode & 0o777)).to eq("600")
      expect(rendered.inspect).not_to include("sa-token")
    end

    it "honors the inject name, server and CA overrides, and caches per run" do
      stub = stub_vault_write("kubernetes/creds/triage", { service_account_token: "t" })
      creds = described_class.new(vault: Vault::Client.new(address: env["VAULT_ADDR"], token: env["VAULT_TOKEN"]),
                                  dir: creds_dir, env: { "FLEET_K8S_SERVER" => "https://k8s.internal",
                                                         "FLEET_K8S_CA_FILE" => "/ca.crt" })
      spec = credential_spec(inject: { "KUBECONFIG" => "KUBE_CONFIG_PATH" })
      rendered = creds.render(spec)
      expect(rendered.env.keys).to eq(["KUBE_CONFIG_PATH"])
      config = YAML.safe_load_file(rendered.env["KUBE_CONFIG_PATH"])
      expect(config["clusters"].first["cluster"]).to eq("server" => "https://k8s.internal",
                                                        "certificate-authority" => "/ca.crt")
      expect(config["contexts"].first["context"]).not_to have_key("namespace")
      creds.render(spec)
      expect(stub).to have_been_requested.once
    end

    it "leases a named cluster's credential from its own mount, for that cluster's server and CA" do
      stub = stub_vault_write("kubernetes-eu/creds/triage", { service_account_token: "t" })
      clusters = { "eu" => { "server" => "https://eu.k8s", "ca_data" => "Q0E=" } }
      vault = Vault::Client.new(address: env["VAULT_ADDR"], token: env["VAULT_TOKEN"])
      creds = described_class.new(vault: vault, dir: creds_dir,
                                  env: { "FLEET_K8S_CLUSTERS" => JSON.generate(clusters) })
      config = YAML.safe_load_file(creds.render(credential_spec(cluster: "eu")).env["KUBECONFIG"])
      expect(config["clusters"].first["cluster"]).to eq("server" => "https://eu.k8s",
                                                        "certificate-authority-data" => "Q0E=")
      expect(stub).to have_been_requested
      expect { creds.render(credential_spec(name: "us", cluster: "us")) }
        .to raise_error(error, "kubernetes credential us: cluster us is not configured on this platform (known: eu)")
    end

    it "fails when the lease carries no token, the role is missing or unsafe, or vault returns nothing" do
      stub_vault_write("kubernetes/creds/triage", { other: 1 })
      expect { credentials.render(credential_spec) }.to raise_error(error, /no service_account_token/)
      expect { credentials.render(credential_spec(name: "r", role: nil)) }.to raise_error(error, /needs a role/)
      expect { credentials.render(credential_spec(name: "s", role: "a/b")) }.to raise_error(error, /invalid role/)
      expect { credentials.render(credential_spec(name: "n", namespace: nil)) }
        .to raise_error(error, "kubernetes credential n needs a namespace")
      stub_request(:put, "http://vault.test:8200/v1/kubernetes/creds/gone").to_return(status: 204)
      expect { credentials.render(credential_spec(name: "g", role: "gone")) }
        .to raise_error(error, /returned nothing/)
    end

    it "wraps vault HTTP errors without echoing the body" do
      stub_request(:put, "http://vault.test:8200/v1/kubernetes/creds/triage")
        .to_return(status: 403, body: { errors: ["permission denied secret-ish"] }.to_json)
      expect { credentials.render(credential_spec) }.to raise_error(error) { |e|
        expect(e.message).to include("vault write of kubernetes/creds/triage", "HTTP 403")
        expect(e.message).not_to include("secret-ish")
      }
    end
  end

  describe "kv" do
    it "maps data keys to upper-cased env vars by default" do
      stub_vault_read("secret/data/teams/pay/pagerduty", { data: { api_key: "k1", "region" => "eu" } })
      rendered = credentials.render(credential_spec(name: "pd", engine: "kv", path: "secret/teams/pay/pagerduty"))
      expect(rendered.env).to eq("API_KEY" => "k1", "REGION" => "eu")
      expect(rendered.files).to eq({})
    end

    it "uses the inject mapping when present and validates keys" do
      stub_vault_read("secret/data/x", { data: { token: "t" } })
      spec = credential_spec(name: "x", engine: "kv", path: "secret/x", inject: { "PD_TOKEN" => "token" })
      expect(credentials.render(spec).env).to eq("PD_TOKEN" => "t")
      bad = credential_spec(name: "y", engine: "kv", path: "secret/x", inject: { "PD_TOKEN" => "nope" })
      expect { credentials.render(bad) }.to raise_error(error, /no key "nope"/)
      expect { credentials.render(credential_spec(name: "z", engine: "kv")) }.to raise_error(error, /needs a path/)
      stub_vault_read("secret/data/empty", {})
      expect(credentials.render(credential_spec(name: "e", engine: "kv", path: "secret/empty")).env).to eq({})
    end

    it "wraps vault read errors without echoing the body" do
      stub_request(:get, "http://vault.test:8200/v1/secret/data/x").to_return(status: 403, body: "secret-ish")
      expect { credentials.render(credential_spec(name: "x", engine: "kv", path: "secret/x")) }
        .to raise_error(error, "vault read of secret/data/x for credential x failed with HTTP 403")
    end
  end

  describe "kv paths" do
    it "reads <mount>/data/<path> for a <mount>/<path> credential, never a doubled prefix" do
      stub = stub_vault_read("secret/data/fleet/notion/payments", { data: { token: "n" } })
      kv = described_class.new(vault: Vault::Client.new(address: env["VAULT_ADDR"], token: env["VAULT_TOKEN"]))
      spec = credential_spec(name: "notion", engine: "kv", path: "secret/fleet/notion/payments")
      expect(kv.render(spec).env).to eq("TOKEN" => "n")
      expect(stub).to have_been_requested.once
      stub_vault_read("team-kv/data/pd", { data: { key: "k" } })
      expect(kv.render(credential_spec(name: "pd", engine: "kv", path: "team-kv/pd")).env).to eq("KEY" => "k")
    end

    it "refuses a path without a mount or one that already names the API path" do
      expect { credentials.render(credential_spec(name: "a", engine: "kv", path: "notion")) }
        .to raise_error(error, %r{kv credential a: kv path "notion" must be <mount>/<path>})
      expect { credentials.render(credential_spec(name: "b", engine: "kv", path: "secret/data/fleet/x")) }
        .to raise_error(error, %r{names the KV v2 API path; .*\(secret/fleet/x\)})
    end
  end

  describe "#value_for" do
    it "returns a kv secret's only value, or the key the credential's inject maps the variable to" do
      stub = stub_vault_read("secret/data/one", { data: { anything: "tok-1" } })
      expect(credentials.value_for(credential_spec(name: "one", engine: "kv", path: "secret/one"), "NOTION_TOKEN"))
        .to eq("tok-1")
      stub_vault_read("secret/data/two", { data: { token: "tok-2", region: "eu" } })
      two = credential_spec(name: "two", engine: "kv", path: "secret/two", inject: { "NOTION_TOKEN" => "token" })
      expect(credentials.value_for(two, "NOTION_TOKEN")).to eq("tok-2")
      expect(credentials.render(two).env).to eq("NOTION_TOKEN" => "tok-2")
      ambiguous = credential_spec(name: "three", engine: "kv", path: "secret/two")
      expect { credentials.value_for(ambiguous, "X") }.to raise_error(error, /has 2 keys; map X/)
      missing = credential_spec(name: "four", engine: "kv", path: "secret/two", inject: { "X" => "nope" })
      expect { credentials.value_for(missing, "X") }.to raise_error(error, /no key "nope"/)
      credentials.value_for(credential_spec(name: "one", engine: "kv", path: "secret/one"), "OTHER")
      expect(stub).to have_been_requested.once
    end

    it "returns a kubernetes credential's kubeconfig path and refuses multi-value engines" do
      stub_vault_write("kubernetes/creds/triage", { service_account_token: "sa" })
      expect(credentials.value_for(credential_spec, "KUBECONFIG")).to eq(File.join(creds_dir, "k8s.kubeconfig"))
      stub_vault_write("aws/creds/r", { access_key: "AKIA", secret_key: "s", security_token: "t" })
      expect { credentials.value_for(credential_spec(name: "a", engine: "aws", role: "r"), "AWS") }
        .to raise_error(error, /aws credential a cannot be injected as the single value AWS/)
    end
  end

  describe "approval-gated credentials" do
    let(:gated) { credential_spec(name: "rollback", role: "rollback", require_approval: true) }

    it "are leased only for an approved invocation and never as a server value" do
      stub = stub_vault_write("kubernetes/creds/rollback", { service_account_token: "rw" })
      expect { credentials.render(gated) }.to raise_error(error, /rollback requires approval/)
      expect { credentials.env_for([gated]) }.to raise_error(error, /requires approval/)
      expect { credentials.value_for(gated, "KUBECONFIG") }.to raise_error(error, /requires approval/)
      expect(stub).not_to have_been_requested
      expect(credentials.env_for([gated], approved: true)).to eq("KUBECONFIG" => File.join(creds_dir,
                                                                                           "rollback.kubeconfig"))
      expect { credentials.render(gated) }.to raise_error(error, /requires approval/)
    end

    it "gate every engine the same way" do
      %w[aws database github].each do |engine|
        spec = credential_spec(name: "g-#{engine}", engine: engine, require_approval: true)
        expect { credentials.render(spec) }.to raise_error(error, /g-#{engine} requires approval/)
        expect { credentials.value_for(spec, "X") }.to raise_error(error, /requires approval/)
      end
    end
  end

  describe "aws" do
    let(:sts) { { access_key: "ASIA", secret_key: "s", security_token: "sess" } }

    it "asks Vault for STS credentials with the session length and renders AWS_* variables" do
      stub = stub_vault_write("aws/creds/reader", sts)
      spec = credential_spec(name: "aws", engine: "aws", role: "reader", ttl_seconds: 600, region: "eu-west-1")
      env = credentials.render(spec).env
      expect(env).to eq("AWS_ACCESS_KEY_ID" => "ASIA", "AWS_SECRET_ACCESS_KEY" => "s", "AWS_SESSION_TOKEN" => "sess",
                        "AWS_EC2_METADATA_DISABLED" => "true", "AWS_REGION" => "eu-west-1",
                        "AWS_DEFAULT_REGION" => "eu-west-1")
      expect(stub.with(body: { ttl: "900s" }.to_json)).to have_been_requested # STS minimum
    end

    it "accepts a session_token field, and refuses leases that are not STS or carry no key" do
      stub_vault_write("aws/creds/fed", { access_key: "ASIA", secret_key: "s", session_token: "t" })
      env = credentials.render(credential_spec(name: "a0", engine: "aws", role: "fed")).env
      expect(env["AWS_SESSION_TOKEN"]).to eq("t")
      expect(env).not_to have_key("AWS_REGION")
      stub_vault_write("aws/creds/static", { access_key: "AKIA", secret_key: "s" })
      expect { credentials.render(credential_spec(name: "a1", engine: "aws", role: "static")) }
        .to raise_error(error, /a1 is not STS \(no session token\)/)
      stub_vault_write("aws/creds/empty", { secret_key: "s" })
      expect { credentials.render(credential_spec(name: "a2", engine: "aws", role: "empty")) }
        .to raise_error(error, /no access key/)
    end
  end

  describe "database" do
    let(:spec) do
      credential_spec(name: "pg-ro", engine: "database", role: "ro",
                      target: "postgres://db.internal:6432/payments?sslmode=verify-full")
    end

    it "renders libpq variables for psql and the URL for a catalog server" do
      stub = stub_vault_read("database/creds/ro", { username: "v-ro-1", password: "p@ss/word" })
      rendered = credentials.render(spec)
      expect(rendered.env).to eq("PGHOST" => "db.internal", "PGPORT" => "6432", "PGDATABASE" => "payments",
                                 "PGUSER" => "v-ro-1", "PGPASSWORD" => "p@ss/word", "PGSSLMODE" => "verify-full")
      expect(credentials.value_for(spec, "DATABASE_URL"))
        .to eq("postgresql://v-ro-1:p%40ss%2Fword@db.internal:6432/payments?sslmode=verify-full")
      expect(stub).to have_been_requested.once
    end

    it "defaults the port and leaves sslmode to libpq when the target names none" do
      stub_vault_read("database/creds/ro", { username: "u", password: "p" })
      plain = credential_spec(name: "pg", engine: "database", role: "ro", target: "postgresql://db/app")
      expect(credentials.render(plain).env).to include("PGPORT" => "5432", "PGDATABASE" => "app")
      expect(credentials.render(plain).env).not_to have_key("PGSSLMODE")
      expect(credentials.value_for(plain, "URL")).to eq("postgresql://u:p@db:5432/app")
    end

    it "fails without a target, with an invalid one, or without a username" do
      expect { credentials.render(credential_spec(name: "n", engine: "database", role: "ro")) }
        .to raise_error(error, /needs a target/)
      stub_vault_read("database/creds/ro", { password: "p" })
      expect { credentials.render(spec) }.to raise_error(error, /no username/)
      stub_vault_read("database/creds/ro", { username: "u", password: "p" })
      bad = credential_spec(name: "b", engine: "database", role: "ro", target: "postgres://h d/x")
      expect { credentials.render(bad) }.to raise_error(error, /b has an invalid target/)
    end
  end

  describe "github" do
    let(:broker) { "http://control.test:3000/credentials/github" }
    let(:spec) { credential_spec(name: "gh", engine: "github", role: nil) }
    let(:creds) do
      described_class.from_env(env: env.merge("FLEET_CREDENTIAL_BROKER_URL" => "http://control.test:3000/"),
                               dir: creds_dir)
    end

    define_method(:answer) do |body, status: 200|
      stub_request(:post, broker).to_return(status: status, body: body.is_a?(String) ? body : body.to_json,
                                            headers: { "Content-Type" => "application/json" })
    end

    it "asks the broker by name with the run token and renders gh, GITHUB_TOKEN and a git helper" do
      stub = answer({ token: "ghs_x", expires_at: "2026-11-08T13:00:00Z", ttl_seconds: 3600, host: "github.com" })
      rendered = creds.render(spec)
      expect(rendered.env).to include("GH_TOKEN" => "ghs_x", "GITHUB_TOKEN" => "ghs_x", "GIT_CONFIG_COUNT" => "2",
                                      "GIT_CONFIG_KEY_0" => "credential.https://github.com.helper",
                                      "GIT_CONFIG_VALUE_0" => "", "GIT_TERMINAL_PROMPT" => "0")
      expect(rendered.env["GIT_CONFIG_VALUE_1"]).to include("password=$GH_TOKEN")
      expect(rendered.env["GIT_CONFIG_VALUE_1"]).not_to include("ghs_x")
      expect(rendered.env).not_to have_key("GH_HOST")
      expect(creds.value_for(spec, "GITHUB_TOKEN")).to eq("ghs_x")
      expect(stub.with(headers: { "X-Vault-Token" => "hvs.run" }, body: { credential: "gh" }.to_json))
        .to have_been_requested.once
    end

    it "points gh at a GitHub Enterprise host" do
      answer({ token: "ghs_e", ttl_seconds: 3600, host: "github.example.com" })
      expect(creds.render(spec).env).to include("GH_HOST" => "github.example.com", "GH_ENTERPRISE_TOKEN" => "ghs_e",
                                                "GIT_CONFIG_KEY_1" => "credential.https://github.example.com.helper")
    end

    it "fails on a refusal, a bad answer, an unreachable broker or no broker at all" do
      answer({ error: "no" }, status: 403)
      expect { creds.render(spec) }.to raise_error(error, "the GitHub broker refused gh with HTTP 403")
      answer("not json")
      expect { creds.render(spec) }.to raise_error(error, /not JSON/)
      answer("[1]")
      expect { creds.render(spec) }.to raise_error(error, /no object/)
      answer({ token: "", host: "github.com" })
      expect { creds.render(spec) }.to raise_error(error, /returned no token/)
      stub_request(:post, broker).to_raise(Errno::ECONNREFUSED)
      expect { creds.render(spec) }.to raise_error(error, /could not be reached for gh: Errno::ECONNREFUSED/)
      expect { credentials.render(spec) }.to raise_error(error, /needs FLEET_CREDENTIAL_BROKER_URL/)
    end
  end

  describe "lease lifetime" do
    let(:now) { [0] }
    let(:creds) do
      described_class.new(vault: Vault::Client.new(address: env["VAULT_ADDR"], token: env["VAULT_TOKEN"]),
                          dir: creds_dir, env: {}, clock_ms: -> { now.first })
    end

    it "leases again shortly before a lease ends, and keeps leases without a lifetime" do
      stub = stub_vault_write("aws/creds/r", { access_key: "ASIA", secret_key: "s", security_token: "t" },
                              lease_duration: 900)
      spec = credential_spec(name: "a", engine: "aws", role: "r")
      creds.render(spec)
      now[0] = 839_999 # refresh at 900s - 60s
      creds.render(spec)
      expect(stub).to have_been_requested.once
      now[0] = 840_000
      creds.render(spec)
      expect(stub).to have_been_requested.twice
      short = stub_vault_write("aws/creds/s", { access_key: "ASIA", secret_key: "s", security_token: "t" },
                               lease_duration: 60)
      creds.render(credential_spec(name: "s", engine: "aws", role: "s"))
      now[0] += 30_000 # half of a minute-long lease
      creds.render(credential_spec(name: "s", engine: "aws", role: "s"))
      expect(short).to have_been_requested.twice
      kv = stub_vault_read("secret/data/k", { data: { k: "v" } })
      2.times { creds.render(credential_spec(name: "k", engine: "kv", path: "secret/k")) }
      now[0] += 10_000_000
      creds.render(credential_spec(name: "k", engine: "kv", path: "secret/k"))
      expect(kv).to have_been_requested.once
    end
  end

  it "rejects unknown engines and merges env for several specs" do
    expect { credentials.render(credential_spec(name: "pki", engine: "pki")) }.to raise_error(error, /unsupported/)
    stub_vault_read("secret/data/a", { data: { a: "1" } })
    stub_vault_read("secret/data/b", { data: { b: "2" } })
    env = credentials.env_for([credential_spec(name: "a", engine: "kv", path: "secret/a"),
                               credential_spec(name: "b", engine: "kv", path: "secret/b")])
    expect(env).to eq("A" => "1", "B" => "2")
  end
end

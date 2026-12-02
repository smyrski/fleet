# typed: false
# frozen_string_literal: true

require "fleet/credential_rules"

RSpec.describe Fleet::CredentialRules do
  define_method(:spec) do |**fields|
    Fleet::Contracts::CredentialSpec.new(name: "c", **fields)
  end

  define_method(:messages) do |cred, in_sandbox: true|
    described_class.problems(cred, in_sandbox: in_sandbox).map { |p| "#{p.field}: #{p.message}" }
  end

  it "accepts a well-formed credential of every supported engine" do
    expect(messages(spec(engine: "kubernetes", role: "ro", namespace: "payments"))).to eq([])
    expect(messages(spec(engine: "kv", path: "secret/team/x"))).to eq([])
    expect(messages(spec(engine: "aws", role: "reader", region: "eu-west-1", ttl_seconds: 900))).to eq([])
    expect(messages(spec(engine: "database", role: "ro", target: "postgres://db:5432/app?sslmode=require"))).to eq([])
    expect(messages(spec(engine: "github", repos: %w[org/api org/web],
                         permissions: { "contents" => "read", "pull_requests" => "write" }))).to eq([])
  end

  it "refuses engines the sandbox cannot lease yet" do
    expect(messages(spec(engine: "pki"))).to eq(["engine: pki credentials are not supported yet " \
                                                 "(kubernetes, kv, aws, database, github)"])
  end

  it "refuses fields that belong to another engine" do
    aws = spec(engine: "aws", role: "r", repos: ["o/r"], permissions: { "contents" => "read" },
               path: "secret/x", target: "postgres://h/d")
    expect(messages(aws)).to eq(
      ["path: aws credential c does not take path (only kv credentials do)",
       "target: aws credential c does not take target (only database credentials do)",
       "repos: aws credential c does not take repos (only github credentials do)",
       "permissions: aws credential c does not take permissions (only github credentials do)"]
    )
    github = spec(engine: "github", role: "r", region: "us-east-1", repos: ["o/r"],
                  permissions: { "contents" => "read" })
    expect(messages(github)).to eq(
      ["role: github credential c does not take role (only kubernetes, aws, database credentials do)",
       "region: github credential c does not take region (only aws credentials do)"]
    )
  end

  it "requires a single-segment role for role engines" do
    expect(messages(spec(engine: "kubernetes", namespace: "p"))).to eq(["role: kubernetes credential c needs a role"])
    expect(messages(spec(engine: "database", role: "ro/*", target: "postgres://h/d")))
      .to eq(["role: database credential c has an invalid role \"ro/*\""])
  end

  it "takes a kubernetes credential's cluster, which picks the Vault mount" do
    expect(messages(spec(engine: "kubernetes", role: "ro", namespace: "p", cluster: "Bad_Name")))
      .to eq(["cluster: kubernetes credential c cluster \"Bad_Name\" is not a valid cluster name (a DNS label)"])
    expect(messages(spec(engine: "kv", path: "secret/x", cluster: "eu")))
      .to eq(["cluster: kv credential c does not take cluster (only kubernetes credentials do)"])
    mounts = [nil, "default", "eu"].map { |c| described_class.kubernetes_mount(spec(engine: "kubernetes", cluster: c)) }
    expect(mounts).to eq(%w[kubernetes kubernetes kubernetes-eu])
  end

  it "requires a kubernetes credential to name the namespace Vault issues its token in" do
    expect(messages(spec(engine: "kubernetes", role: "ro")))
      .to eq(["namespace: kubernetes credential c needs a namespace (Vault issues the service account token in it)"])
    expect(messages(spec(engine: "kubernetes", role: "ro", namespace: "Pay_ments")))
      .to eq(["namespace: kubernetes credential c namespace \"Pay_ments\" is not a Kubernetes namespace name"])
    expect(messages(spec(engine: "kv", path: "secret/x", namespace: "payments")))
      .to eq(["namespace: kv credential c does not take namespace (only kubernetes credentials do)"])
    expect(described_class.kubernetes_lease_params(spec(engine: "kubernetes", role: "ro", namespace: "payments")))
      .to eq(kubernetes_namespace: "payments", ttl: "1800s")
    expect { described_class.kubernetes_lease_params(spec(engine: "kubernetes", role: "ro")) }
      .to raise_error(ArgumentError, "kubernetes credential c needs a namespace")
  end

  it "checks kv paths" do
    expect(messages(spec(engine: "kv"))).to eq(["path: kv credential c needs a path"])
    expect(messages(spec(engine: "kv", path: "nomount")).first).to include("must be <mount>")
  end

  it "keeps aws sessions between 15 minutes and an hour, in a real region" do
    expect(messages(spec(engine: "aws", role: "r", ttl_seconds: 600, region: "mars")))
      .to eq(["ttl: aws credential c ttl must be 15m to 1h (STS session length), not 600s",
              "region: aws credential c region \"mars\" is not an AWS region"])
    expect(messages(spec(engine: "aws", role: "r", ttl_seconds: 7200)).first).to include("not 7200s")
  end

  it "asks a database credential for a credential-free target only when the sandbox uses it" do
    expect(messages(spec(engine: "database", role: "ro"), in_sandbox: false)).to eq([])
    expect(messages(spec(engine: "database", role: "ro")))
      .to eq(["target: database credential c is bound to a server or script and needs a target " \
              "(postgres://host:port/dbname)"])
    expect(messages(spec(engine: "database", role: "ro", target: "postgres://u:p@h/d"), in_sandbox: false))
      .to eq(["target: database credential c target must not carry credentials; they come from Vault"])
  end

  it "scopes github tokens to named repositories of one owner and named repository permissions" do
    expect(messages(spec(engine: "github"))).to eq(
      ["repos: github credential c needs repos; a token for every repository of the installation is never issued",
       "permissions: github credential c needs permissions; a token with every permission of the app is never issued"]
    )
    expect(messages(spec(engine: "github", repos: ["api", "o/*"], permissions: { "contents" => "read" })))
      .to eq(["repos: github credential c repos must be owner/name: api, o/*"])
    expect(messages(spec(engine: "github", repos: %w[a/x b/y], permissions: { "contents" => "read" })))
      .to eq(["repos: github credential c names repos of 2 owners (a, b); one token covers one installation, " \
              "so declare one credential per owner"])
    expect(messages(spec(engine: "github", repos: ["o/r"], permissions: { "members" => "admin" }))).to eq(
      ["permissions: github credential c: members is not a repository permission",
       "permissions: github credential c: members must be read or write, not \"admin\""]
    )
  end

  it "clamps the STS session length and raises on an unusable role" do
    expect(described_class.aws_ttl_seconds(spec(engine: "aws", ttl_seconds: 60))).to eq(900)
    expect(described_class.aws_ttl_seconds(spec(engine: "aws", ttl_seconds: 1800))).to eq(1800)
    expect(described_class.aws_ttl_seconds(spec(engine: "aws", ttl_seconds: 9000))).to eq(3600)
    expect(described_class.role!(spec(engine: "aws", role: "r"))).to eq("r")
    expect { described_class.role!(spec(engine: "aws", role: "../x")) }.to raise_error(ArgumentError, /invalid role/)
  end
end

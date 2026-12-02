# typed: false
# frozen_string_literal: true

require "fleet/controller"
require "support/agent_fixture"

RSpec.describe Fleet::Controller::CredentialBinding do
  let(:catalog) { Fleet::Controller::Catalog.load }
  let(:loki_token) { Fleet::Contracts::CredentialSpec.new(name: "loki-token", engine: "kv", path: "secret/fleet/loki") }
  let(:notion_token) { Fleet::Contracts::CredentialSpec.new(name: "notion-token", engine: "kv", path: "secret/fleet/notion") }
  let(:k8s) { Fleet::Contracts::CredentialSpec.new(name: "k8s-ro", engine: "kubernetes", role: "ro", namespace: "p") }
  let(:gated) do
    Fleet::Contracts::CredentialSpec.new(name: "loki-rw", engine: "kv", path: "secret/loki-rw", require_approval: true)
  end
  let(:declared) { [loki_token, notion_token, k8s, gated] }

  define_method(:bind) do |ref, names, creds = declared, entry: catalog.fetch(ref), write: []|
    config = Fleet::Schema::McpToolConfig.new(ref: ref, credentials: names, write_credentials: write,
                                              split: !write.empty?)
    described_class.bind(entry, config, creds)
  end

  # The loki entry with some fields replaced: `service: false` makes it a team server.
  define_method(:loki_with) do |**overrides|
    loki = catalog.fetch("loki")
    Fleet::Controller::CatalogEntry.new(
      **Fleet::Controller::CatalogEntry.props.keys.to_h { |k| [k, loki.public_send(k)] }, **overrides
    )
  end

  define_method(:bound) do |bindings|
    bindings.map { |b| [b.need.inject, b.credential.name] }
  end

  describe "the loki/notion case from examples/k8s-alert-triage" do
    it "gives each server the credential named for it, never the first kv credential" do
      loki = bind("loki", ["loki-token"])
      notion = bind("notion", ["notion-token"])
      expect([loki.ok?, notion.ok?]).to eq([true, true])
      expect(bound(loki.bindings)).to eq([%w[LOKI_TOKEN loki-token]])
      expect(bound(notion.bindings)).to eq([%w[NOTION_TOKEN notion-token]])
      expect(loki.write_bindings).to eq([])
    end

    it "does not fall back to engine matching when notion names nothing, even with one kv credential declared" do
      notion = bind("notion", [], [loki_token])
      expect(notion.ok?).to be(false)
      expect(notion.bindings).to eq([])
      expect(notion.errors).to eq(["notion needs a kv credential for NOTION_TOKEN; declare one under credentials " \
                                   "and name it in this entry's credentials"])
    end

    it "refuses to guess when an entry names two credentials of the needed engine" do
      notion = bind("notion", %w[loki-token notion-token])
      expect(notion.bindings).to eq([])
      expect(notion.errors).to eq(["notion needs one kv credential for NOTION_TOKEN but this entry's credentials " \
                                   "name 2: loki-token, notion-token"])
    end
  end

  it "rejects unknown, repeated and unneeded names" do
    result = bind("loki", %w[loki-token loki-token ghost k8s-ro])
    expect(bound(result.bindings)).to eq([%w[LOKI_TOKEN loki-token]])
    expect(result.errors).to eq([
                                  "credential loki-token is named 2 times",
                                  "unknown credential ghost; declare it under credentials",
                                  "credential k8s-ro (engine kubernetes) is not needed by loki; " \
                                  "a server only receives the credentials it declares"
                                ])
  end

  it "rejects credentials named for a server that needs none and binds nothing for one that names none" do
    entry = loki_with(credentials: [])
    expect(bind("loki", ["loki-token"], entry: entry).errors.first).to include("is not needed by loki")
    expect(bind("loki", [], entry: entry).ok?).to be(true)
  end

  it "binds an optional need when one is named and leaves it unbound when none is" do
    prometheus = catalog.fetch("prometheus")
    expect(bind("prometheus", [], entry: prometheus).bindings).to eq([])
    expect(bind("prometheus", [], entry: prometheus).ok?).to be(true)
    expect(bind("prometheus", ["loki-token"], entry: prometheus).bindings.map { |b| b.credential.name })
      .to eq(["loki-token"])
    expect(bind("prometheus", %w[loki-token notion-token], entry: prometheus).errors.first)
      .to include("needs one kv credential for PROMETHEUS_TOKEN")
  end

  it "treats two needs on one engine as ambiguous" do
    needs = [Fleet::Controller::CatalogCredential.new(engine: "kv", inject: "A_TOKEN"),
             Fleet::Controller::CatalogCredential.new(engine: "kv", inject: "B_TOKEN")]
    result = bind("loki", %w[loki-token notion-token], entry: loki_with(credentials: needs, service: false))
    expect(result.bindings).to eq([])
    expect(result.errors).to eq([
                                  "loki declares 2 kv credentials; a name list cannot say which goes to A_TOKEN",
                                  "loki declares 2 kv credentials; a name list cannot say which goes to B_TOKEN",
                                  "loki is streamable and declares 2 credentials; it can receive one, as its " \
                                  "bearer token"
                                ])
  end

  it "limits a streamable team server to one need, but not a stdio one or a platform tool service" do
    needs = [Fleet::Controller::CatalogCredential.new(engine: "kv", inject: "A_TOKEN"),
             Fleet::Controller::CatalogCredential.new(engine: "kubernetes", inject: "KUBECONFIG")]
    expect(bind("loki", %w[loki-token k8s-ro], entry: loki_with(credentials: needs, service: false)).errors)
      .to eq(["loki is streamable and declares 2 credentials; it can receive one, as its bearer token"])
    stdio = loki_with(credentials: needs, service: false, transport: "stdio")
    expect(bind("loki", %w[loki-token k8s-ro], entry: stdio).ok?).to be(true)
    expect(bind("loki", %w[loki-token k8s-ro], entry: loki_with(credentials: needs)).ok?).to be(true)
  end

  it "never binds an approval-gated credential to a team catalog server" do
    result = bind("loki", ["loki-rw"], entry: loki_with(service: false))
    expect(result.errors).to eq(["credential loki-rw requires approval; a catalog server cannot receive it"])
  end

  describe "a platform tool service's read and write bindings (ADR-0011)" do
    it "binds read tools and write tools separately, and a gated credential only for writes" do
      result = bind("loki", ["loki-token"], write: ["loki-rw"])
      expect(result.ok?).to be(true)
      expect(bound(result.bindings)).to eq([%w[LOKI_TOKEN loki-token]])
      expect(bound(result.write_bindings)).to eq([%w[LOKI_TOKEN loki-rw]])
    end

    it "keeps a gated credential out of the read binding" do
      expect(bind("loki", ["loki-rw"]).errors)
        .to eq(["credential loki-rw requires approval; bind it under loki's write credentials, which only an " \
                "approved write call leases"])
    end

    it "applies the naming rules to each list" do
      result = bind("loki", ["loki-token"], write: %w[loki-rw loki-rw notion-token])
      expect(result.errors).to eq([
                                    "credential loki-rw is named 2 times in write",
                                    "loki needs one kv credential for LOKI_TOKEN but this entry's write " \
                                    "credentials name 2: loki-rw, notion-token"
                                  ])
    end

    it "is refused for a team catalog server" do
      result = bind("loki", ["loki-token"], entry: loki_with(service: false), write: ["notion-token"])
      expect(result.errors).to eq(["loki is not a platform tool service; only those bind read and write credentials " \
                                   "separately. Name its credentials in one list"])
      expect(result.bindings).to eq([])
    end
  end
end

# typed: false
# frozen_string_literal: true

require "fleet/kubernetes_clusters"

RSpec.describe Fleet::KubernetesClusters do
  it "reads clusters by name from FLEET_K8S_CLUSTERS" do
    raw = { "default" => { "server" => "https://10.0.0.1/", "ca_file" => "/etc/ca.crt" },
            "eu" => { "server" => "https://eu.k8s", "ca_data" => "Q0E=" } }
    clusters = described_class.from_env({ "FLEET_K8S_CLUSTERS" => JSON.generate(raw), "FLEET_K8S_SERVER" => "x" })
    default = clusters.fetch("default")
    expect([default.name, default.server, default.ca_file, default.ca_data])
      .to eq(["default", "https://10.0.0.1", "/etc/ca.crt", nil])
    expect(clusters.fetch("eu").ca_data).to eq("Q0E=")
    expect(clusters.find("us")).to be_nil
    expect { clusters.fetch("us") }.to raise_error(described_class::Error, "cluster us is not configured on this " \
                                                                           "platform (known: default, eu)")
  end

  it "falls back to FLEET_K8S_SERVER for the default cluster, and has none without either" do
    legacy = described_class.from_env({ "FLEET_K8S_SERVER" => "https://k8s", "FLEET_K8S_CA_FILE" => "/ca" })
    expect([legacy.fetch("default").server, legacy.fetch("default").ca_file]).to eq(["https://k8s", "/ca"])
    none = described_class.from_env({})
    expect(none.empty?).to be(true)
    expect { none.fetch("default") }.to raise_error(described_class::Error, /\(known: none\)/)
  end

  it "rejects malformed configuration" do
    bad = ->(value) { -> { described_class.from_env({ "FLEET_K8S_CLUSTERS" => value }) } }
    expect(&bad.call("{")).to raise_error(described_class::Error, /not valid JSON/)
    expect(&bad.call("[]")).to raise_error(described_class::Error, /must be a JSON object/)
    expect(&bad.call('{"a": 1}')).to raise_error(described_class::Error,
                                                 "FLEET_K8S_CLUSTERS: cluster a must be an object")
    expect(&bad.call('{"a": {"server": "k8s:443"}}')).to raise_error(described_class::Error,
                                                                     /needs an http\(s\) server/)
    expect(&bad.call('{"a": {"server": "https://k", "ca_file": "f", "ca_data": "d"}}'))
      .to raise_error(described_class::Error, /takes ca_file or ca_data, not both/)
  end
end

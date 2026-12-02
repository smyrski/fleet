# typed: false
# frozen_string_literal: true

require "yaml"
require "fleet"
require "support/factories"
require "support/fake_kubernetes"

# Builds what the kubernetes tool service sees behind its mount, for specs: a plan whose
# tools are the catalog entry's (with the given pins, enum constraints and approvals), a
# RunContext for one call, and leases of `k8s-ro` / `k8s-rw` naming their namespace and
# cluster. The API is a FakeKubernetes behind WebMock at https://k8s.test.
module KubernetesService
  CATALOG = YAML.safe_load_file(File.expand_path("../../lib/fleet/controller/catalog/kubernetes.yaml", __dir__))
  SERVER = "https://k8s.test"

  # rubocop:disable Metrics/ParameterLists -- one keyword per plan variation the specs need
  def self.plan(pins: { "namespace" => "payments" }, enums: {}, allow: nil, gated: true, approved: nil, cluster: nil)
    # rubocop:enable Metrics/ParameterLists
    c = Fleet::Contracts
    tools = CATALOG.dig("spec", "tools").map do |name, tool|
      schema = JSON.parse(JSON.generate(tool["input_schema"]))
      enums.each { |param, values| (schema["properties"][param] ||= { "type" => "string" })["enum"] = values }
      pinned = pins.dup
      pinned["allow"] = allow if allow && name == "request"
      needs = approved.nil? ? tool["risk"] != "read" : approved.include?(name)
      Factories.tool_schema(name: "kubernetes__#{name}", server: "kubernetes", risk: tool["risk"],
                            requires_approval: needs, pinned_arguments: pinned, input_schema: schema)
    end
    Factories.run_plan(
      tools: tools,
      credentials: [c::CredentialSpec.new(name: "k8s-ro", engine: "kubernetes", role: "ro", namespace: "payments",
                                          cluster: cluster),
                    c::CredentialSpec.new(name: "k8s-rw", engine: "kubernetes", role: "rw", namespace: "payments",
                                          cluster: cluster, require_approval: gated)],
      mcp_servers: [c::McpServerSpec.new(name: "kubernetes", transport: "streamable", service: true,
                                         credentials: ["k8s-ro"], write_credentials: ["k8s-rw"])]
    )
  end

  def self.lease(spec, cluster: nil)
    Fleet::MCP::Lease.new(name: spec.name, engine: "kubernetes",
                          fields: { "token" => "token-#{spec.name}", "namespace" => "payments",
                                    "cluster" => cluster || spec.cluster || "default" })
  end
end

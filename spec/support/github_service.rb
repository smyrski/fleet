# typed: false
# frozen_string_literal: true

require "yaml"
require "fleet"
require "support/factories"
require "support/fake_github_api"

# Builds what the github tool service sees behind its mount, for specs: a plan whose tools are
# the catalog entry's (with the given pins, enum constraints and approvals), the read and write
# credentials `gh-ro` / `gh-rw` on acme/payments-api and acme/web, and leases of them whose
# token names the credential and its mode. The API is a FakeGithubApi behind WebMock at
# https://api.github.test.
module GithubService
  CATALOG = YAML.safe_load_file(File.expand_path("../../lib/fleet/controller/catalog/github.yaml", __dir__))
  API = "https://api.github.test"
  REPOS = %w[acme/payments-api acme/web].freeze

  # rubocop:disable Metrics/ParameterLists -- one keyword per plan variation the specs need
  def self.plan(pins: {}, enums: {}, items: {}, allow: nil, gated: true, approved: nil, write_binding: true,
                repos: REPOS)
    # rubocop:enable Metrics/ParameterLists
    tools = CATALOG.dig("spec", "tools").map do |name, tool|
      pinned = pins.dup
      pinned["allow"] = allow if allow && name == "request"
      needs = approved.nil? ? tool["risk"] != "read" : approved.include?(name)
      Factories.tool_schema(name: "github__#{name}", server: "github", risk: tool["risk"],
                            requires_approval: needs, pinned_arguments: pinned,
                            input_schema: schema(tool, enums, items[name] || {}))
    end
    credentials_plan(tools, gated: gated, write_binding: write_binding, repos: repos)
  end

  # The catalog schema with the agent's list constraints: `enums` on parameters, `items` on
  # an array parameter's items.
  def self.schema(tool, enums, items)
    schema = JSON.parse(JSON.generate(tool["input_schema"]))
    enums.each { |param, values| (schema["properties"][param] ||= { "type" => "string" })["enum"] = values }
    items.each { |param, values| schema["properties"][param]["items"]["enum"] = values }
    schema
  end

  def self.credentials_plan(tools, gated:, write_binding:, repos:)
    c = Fleet::Contracts
    Factories.run_plan(
      tools: tools,
      credentials: [c::CredentialSpec.new(name: "gh-ro", engine: "github", repos: repos,
                                          permissions: { "contents" => "read", "pull_requests" => "read" }),
                    c::CredentialSpec.new(name: "gh-rw", engine: "github", repos: ["acme/payments-api"],
                                          permissions: { "contents" => "write", "pull_requests" => "write" },
                                          require_approval: gated)],
      mcp_servers: [c::McpServerSpec.new(name: "github", transport: "streamable", service: true,
                                         credentials: ["gh-ro"], write_credentials: write_binding ? ["gh-rw"] : [])]
    )
  end

  # A ServiceCredentials double whose github leases carry "token-<credential>-<ro|rw>".
  def self.credentials(rspec)
    rspec.instance_double(Fleet::MCP::ServiceCredentials).tap do |double|
      rspec.allow(double).to rspec.receive(:lease) do |_run, spec, **opts|
        Fleet::MCP::Lease.new(name: spec.name, engine: "github",
                              fields: { "token" => "token-#{spec.name}-#{opts[:read_only] ? 'ro' : 'rw'}",
                                        "expires_at" => "2026-11-13T13:00:00Z", "host" => "github.com" })
      end
    end
  end
end

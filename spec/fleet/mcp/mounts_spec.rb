# typed: false
# frozen_string_literal: true

require "fleet"
require "rack/mock"
require "support/factories"

RSpec.describe Fleet::MCP::Mounts do
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:whoami) do
    MCP::Tool.define(name: "whoami", input_schema: { properties: {} }) do |server_context: nil, **|
      ctx = Fleet::MCP::RunContext.require!(server_context)
      MCP::Tool::Response.new([{ type: "text", text: "run=#{ctx.run_id} server=#{ctx.server} call=#{ctx.call_id}" }])
    end
  end
  let(:server) { MCP::Server.new(name: "t", version: "0", tools: [whoami]) }
  let(:tools_list) { { jsonrpc: "2.0", id: 1, method: "tools/list", params: {} }.to_json }
  let(:call_whoami) do
    { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "whoami", arguments: {} } }.to_json
  end
  let(:plan) do
    Factories.run_plan(mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "loki", transport: "streamable",
                                                                         service: true),
                                     Fleet::Contracts::McpServerSpec.new(name: "team", transport: "streamable")])
  end

  before do
    described_class.store = store
    store.create_run(Factories.run_record(run_id: "run_1", status: "running"))
  end

  after do
    described_class.env = nil
    described_class.logger = nil
    described_class.store = nil
    described_class.credentials = nil
  end

  define_method(:mint) do |run_id = "run_1", plan: self.plan|
    bearer, digest = Fleet::Registry::MountTokens.mint
    store.mount_tokens.issue(Fleet::Registry::MountTokenRecord.new(digest: digest, run_id: run_id, plan: plan,
                                                                   created_at: "2026-11-13T00:00:00Z"))
    bearer
  end

  define_method(:call) do |app, path, method: "POST", body: nil, headers: {}|
    env = Rack::MockRequest.env_for(path, method: method, input: body,
                                          "CONTENT_TYPE" => "application/json",
                                          "HTTP_ACCEPT" => "application/json, text/event-stream")
    headers.each { |k, v| env[k] = v }
    status, _, body_parts = app.call(env)
    [status, body_parts.respond_to?(:each) ? body_parts.to_a.join : body_parts.to_s]
  end

  define_method(:bearer) { |token| { "HTTP_AUTHORIZATION" => "Bearer #{token}" } }

  describe ".rack_app" do
    let(:app) { described_class.rack_app(server, "loki") }

    it "serves health without auth and refuses a missing, malformed or unknown bearer" do
      expect(call(app, "/health", method: "GET").first).to eq(200)
      expect(call(app, "/", body: tools_list).first).to eq(401)
      expect(call(app, "/", body: tools_list, headers: bearer("nope")).first).to eq(401)
      expect(call(app, "/", body: tools_list, headers: { "HTTP_AUTHORIZATION" => "Basic #{mint}" }).first).to eq(401)
      expect(call(app, "/", body: tools_list, headers: { "HTTP_AUTHORIZATION" => "Bearer  " }).first).to eq(401)
    end

    it "hands the server the run behind a live bearer, with the tool call id the sandbox sent" do
      token = mint
      status, body = call(app, "/", body: call_whoami,
                                    headers: bearer(token).merge("HTTP_X_FLEET_TOOL_CALL" => "toolu_9"))
      expect(status).to eq(200)
      expect(JSON.parse(body).dig("result", "content", 0, "text")).to eq("run=run_1 server=loki call=toolu_9")
      _, plain = call(app, "/", body: call_whoami, headers: bearer(token))
      expect(JSON.parse(plain).dig("result", "content", 0, "text")).to eq("run=run_1 server=loki call=")
      expect(store.mount_tokens.resolve(token)&.run_id).to eq("run_1")
    end

    it "refuses a revoked bearer, a closed or unknown run, and a run whose plan has no such tool service" do
      revoked = mint
      store.mount_tokens.revoke_run("run_1", now: "2026-11-13T01:00:00Z")
      expect(call(app, "/", body: tools_list, headers: bearer(revoked)).first).to eq(401)
      expect(store.mount_tokens.revoke_run("run_1", now: "2026-11-13T01:00:00Z")).to eq(0)
      ghost = mint("run_ghost")
      expect(call(app, "/", body: tools_list, headers: bearer(ghost)).first).to eq(401)
      store.create_run(Factories.run_record(run_id: "run_done", status: "succeeded"))
      expect(call(app, "/", body: tools_list, headers: bearer(mint("run_done"))).first).to eq(401)
      team = described_class.rack_app(server, "team") # in the plan, but not a platform tool service
      expect(call(team, "/", body: tools_list, headers: bearer(mint)).first).to eq(401)
    end
  end

  describe ".configured" do
    it "builds only servers whose configuration is present and logs the rest" do
      log = StringIO.new
      described_class.logger = Logger.new(log)
      described_class.env = { "LOKI_URL" => "http://loki.test" }
      apps = described_class.configured
      expect(apps.keys).to eq(["loki"])
      expect(log.string).to include("notion skipped: NOTION_DATABASES is required")
      status, body = call(apps["loki"], "/", body: tools_list, headers: bearer(mint))
      expect(status).to eq(200)
      expect(JSON.parse(body)["result"]["tools"].map { |h| h["name"] }).to eq(%w[query label_values labels series])
    end

    it "builds nothing when nothing is configured" do
      described_class.env = {}
      expect(described_class.configured).to eq({})
    end
  end

  describe ".credentials" do
    it "leases under the runs' tool tokens when the process has Vault, and not at all without it" do
      described_class.env = {}
      expect(described_class.credentials).to be_nil
      described_class.credentials = nil
      described_class.env = { "VAULT_ADDR" => "http://vault.test:8200", "VAULT_TOKEN" => "s.control" }
      built = described_class.credentials
      expect(built).to be_a(Fleet::MCP::ServiceCredentials)
      expect(built.instance_variable_get(:@github)).to be_nil
      expect(described_class.credentials).to equal(built)
      described_class.credentials = nil
      described_class.env = described_class.env.merge("FLEET_GITHUB_APP_ID" => "42",
                                                      "FLEET_GITHUB_APP_KEY" => "secret/fleet/github-app")
      expect(described_class.credentials.instance_variable_get(:@github)).to be_a(Fleet::GithubApp::Broker)
      given = Fleet::MCP::ServiceCredentials.new(tool_tokens: Fleet::ToolTokens.new(vault: Vault::Client.new),
                                                 vault_address: "http://v")
      described_class.credentials = given
      expect(described_class.credentials).to equal(given)
    end
  end

  it "uses the process environment, a logger and the ActiveRecord registry by default" do
    described_class.env = nil
    described_class.store = nil
    expect(described_class.env).to be_a(Hash)
    expect(described_class.logger).to be_a(Logger)
    expect(described_class.store).to be_a(Fleet::Registry::ActiveRecordStore)
  end
end

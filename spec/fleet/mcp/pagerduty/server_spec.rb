# typed: false
# frozen_string_literal: true

require "fleet"
require "support/factories"
require "support/pagerduty_api"

RSpec.describe Fleet::MCP::Pagerduty::Server do
  subject(:server) { described_class.new(api: "https://pd.test", max_bytes: max_bytes) }

  let(:max_bytes) { 16_384 }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:secrets) do
    { "pd-ro" => { "token" => "ro-token" }, "pd-rw" => { "token" => "rw-token", "from" => "bot@acme.example" } }
  end
  let(:credentials) do
    instance_double(Fleet::MCP::ServiceCredentials).tap do |double|
      allow(double).to receive(:lease) do |_run, spec|
        Fleet::MCP::Lease.new(name: spec.name, engine: "kv", fields: secrets.fetch(spec.name))
      end
    end
  end
  let(:gated) { true }
  let(:tools) do
    reads = %w[incidents incident oncall services change_events].map do |name|
      Factories.tool_schema(name: "pagerduty__#{name}", server: "pagerduty", risk: "read",
                            pinned_arguments: name == "incidents" ? { "service_id" => "PF9KMXH" } : {})
    end
    writes = %w[add_note acknowledge reassign escalate].map do |name|
      Factories.tool_schema(name: "pagerduty__#{name}", server: "pagerduty", risk: "write", requires_approval: true)
    end
    reads + writes + %w[resolve create_incident].map do |name|
      Factories.tool_schema(name: "pagerduty__#{name}", server: "pagerduty", risk: "destructive",
                            requires_approval: true)
    end
  end
  let(:plan) do
    c = Fleet::Contracts
    Factories.run_plan(
      tools: tools,
      credentials: [c::CredentialSpec.new(name: "pd-ro", engine: "kv", path: "secret/pd-ro"),
                    c::CredentialSpec.new(name: "pd-rw", engine: "kv", path: "secret/pd-rw", require_approval: gated)],
      mcp_servers: [c::McpServerSpec.new(name: "pagerduty", transport: "streamable", service: true,
                                         credentials: ["pd-ro"], write_credentials: ["pd-rw"])]
    )
  end
  let(:json) { { "Content-Type" => "application/json" } }

  define_method(:context) do |call_id: "toolu_1", token: nil, key: "run_1:1:toolu_1"|
    Fleet::MCP::RunContext.new(
      run_id: "run_1", server: "pagerduty", plan: plan, store: store, credentials: credentials,
      call: Fleet::MCP::RunContext::CallInfo.new(id: call_id, approval_token: token, idempotency_key: key),
      clock: -> { Time.utc(2026, 11, 13, 12) }
    )
  end
  define_method(:approve) do |tool, args, call_id: "toolu_1"|
    token, digest = Fleet::Registry::ApprovalTokens.mint
    store.approval_tokens.issue(Fleet::Registry::ApprovalTokenRecord.new(
                                  digest: digest, approval_id: "run_1:1:#{call_id}:#{tool}", run_id: "run_1",
                                  call_id: call_id, tool: tool, issued_at: "2026-11-13T11:00:00Z",
                                  expires_at: "2026-11-13T13:00:00Z",
                                  args_digest: Fleet::Registry::ApprovalTokens.args_digest(args, [])
                                ))
    token
  end
  # One tools/call as the mount makes it: [error?, text].
  define_method(:call) do |name, ctx = context, **args|
    tool = server.tools.find { |t| t.tool_name == name }
    response = tool.call(**args, server_context: Struct.new(:auth_info).new(ctx))
    [response.error?, response.content.first[:text]]
  end
  define_method(:incident_stub) do
    stub_request(:get, "https://pd.test/incidents/Q1")
      .to_return(status: 200, body: { incident: PagerdutyApi.incident(id: "Q1") }.to_json, headers: json)
  end

  it "offers the catalog entry's tools with its descriptions and schemas" do
    built = server.build
    expect(built.tools.keys).to eq(%w[incidents incident oncall services change_events add_note acknowledge reassign
                                      escalate resolve create_incident])
    incident = server.tools.find { |t| t.tool_name == "incident" }
    expect(incident.description).to include("`incident.id` in the trigger payload")
    expect(incident.input_schema_value.to_h).to include(required: ["incident_id"])
    expect(incident.input_schema_value.to_h).not_to have_key(:additionalProperties)
  end

  it "reads with the read credential, the agent's pins applied" do
    stub = stub_request(:get, "https://pd.test/incidents")
           .with(query: hash_including("service_ids" => ["PF9KMXH"]),
                 headers: { "Authorization" => "Token token=ro-token" })
           .to_return(status: 200, body: { incidents: [PagerdutyApi.incident] }.to_json, headers: json)
    expect(call("incidents", service_id: "PF9KMXH")).to match([false, /\A1 incidents \(offset 0\)\nQ2HSEC0VK4XUN2/])
    expect(stub).to have_been_requested
    expect(call("incidents", service_id: "PSEARCH"))
      .to eq([true, 'pagerduty.incidents: service_id is pinned to "PF9KMXH" for this agent'])
  end

  it "caps the output" do
    rows = Array.new(40) { |i| PagerdutyApi.incident(id: "Q#{i}") }
    stub_request(:get, "https://pd.test/incidents").with(query: hash_including({}))
                                                   .to_return(status: 200, body: { incidents: rows }.to_json)
    small = described_class.new(api: "https://pd.test", max_bytes: 600)
    tool = small.tools.find { |t| t.tool_name == "incidents" }
    text = tool.call(service_id: "PF9KMXH", server_context: Struct.new(:auth_info).new(context)).content.first[:text]
    expect(text.bytesize).to be <= 600
    expect(text).to match(/\n\[truncated: \d+ bytes total; narrow the filters or lower the limit\]\z/)
    expect(small.cap("x" * 10)).to eq("x" * 10)
    expect(described_class.new(api: "x", max_bytes: 10).cap("y" * 20)).to start_with("\n[truncated: 20 bytes total")
  end

  it "serves runs only, and only the tools of the run's plan" do
    tool = server.tools.find { |t| t.tool_name == "services" }
    response = tool.call(server_context: nil)
    expect([response.error?, response.content.first[:text]])
      .to eq([true, "this tool serves runs only, through the platform mount"])
    narrow = Factories.run_plan(tools: [], mcp_servers: plan.mcp_servers, credentials: plan.credentials)
    ctx = Fleet::MCP::RunContext.new(run_id: "run_1", server: "pagerduty", plan: narrow, store: store,
                                     credentials: credentials, call: Fleet::MCP::RunContext::CallInfo.new)
    expect(call("services", ctx)).to eq([true, "run run_1 may not call pagerduty.services"])
  end

  describe "an approval-gated write credential" do
    let(:args) { { "incident_id" => "Q1", "content" => "Rolled back." } }

    it "writes only with the call's approval token, once, attributed to the credential's From" do
      expect(call("add_note", incident_id: "Q1", content: "Rolled back."))
        .to eq([true, "pagerduty.add_note needs this call's approval token; none was sent"])
      incident_stub
      stub_request(:get, "https://pd.test/incidents/Q1/notes").to_return(status: 200, body: { notes: [] }.to_json)
      post = stub_request(:post, "https://pd.test/incidents/Q1/notes")
             .with(headers: { "Authorization" => "Token token=rw-token", "From" => "bot@acme.example" })
             .to_return(status: 201, body: { note: { id: "PNEW" } }.to_json)
      token = approve("add_note", args)
      first = call("add_note", context(token: token), incident_id: "Q1", content: "Rolled back.")
      expect(first).to eq([false, "added note PNEW to incident Q1"])
      expect(call("add_note", context(token: token), incident_id: "Q1", content: "Rolled back.")).to eq(first)
      replay = call("add_note", context(token: token, key: "run_1:2:toolu_1"), incident_id: "Q1",
                                                                               content: "Rolled back.")
      expect(replay).to match([true, /approval token is not valid for this call/])
      expect(post).to have_been_requested.once
    end

    it "refuses a write when the credential has no From email" do
      secrets["pd-rw"] = { "token" => "rw-token" }
      token = approve("acknowledge", { "incident_id" => "Q1" })
      expect(call("acknowledge", context(token: token), incident_id: "Q1"))
        .to eq([true, "pagerduty writes need the PagerDuty user's email: add a `from` key to the kv secret of " \
                      "credential pd-rw"])
      secrets["pd-rw"] = { "token" => "rw-token", "from" => "" }
      expect(call("acknowledge", context(token: token), incident_id: "Q1").first).to be(true)
    end
  end

  describe "an ungated write credential" do
    let(:gated) { false }

    it "still requires the approval token for resolve and create_incident, and not for the other writes" do
      expect(call("resolve", incident_id: "Q1"))
        .to eq([true, "pagerduty.resolve needs this call's approval token; none was sent"])
      expect(call("create_incident", service_id: "PF9KMXH", title: "t").first).to be(true)
      incident_stub
      put = stub_request(:put, "https://pd.test/incidents/Q1")
            .to_return(status: 200, body: { incident: PagerdutyApi.incident(id: "Q1", status: "acknowledged") }.to_json)
      expect(call("acknowledge", incident_id: "Q1")).to match([false, /\Aacknowledged; incident Q1/])
      token = approve("resolve", { "incident_id" => "Q1" })
      expect(call("resolve", context(token: token), incident_id: "Q1")).to match([false, /\Aresolved; /])
      expect(put).to have_been_requested.twice
    end

    it "routes every tool to its PagerDuty endpoint" do
      stub_request(:any, /pd\.test/).to_return(status: 404, body: { error: { message: "Not Found" } }.to_json)
      secrets["pd-ro"] = { "key" => "only-value" } # a kv secret's only key is the token
      {
        "incident" => [{ incident_id: "Q1" }, "/incidents/Q1 "],
        "oncall" => [{ service_id: "PF9KMXH" }, "/services/PF9KMXH "],
        "services" => [{ query: "pay" }, "/services/PF9KMXH "],
        "change_events" => [{ service_id: "PF9KMXH" }, "/services/PF9KMXH/change_events "],
        "reassign" => [{ incident_id: "Q1", user_ids: ["P1"] }, "/incidents/Q1 "],
        "escalate" => [{ incident_id: "Q1", escalation_level: 2 }, "/incidents/Q1 "],
        "add_note" => [{ incident_id: "Q1", content: "x" }, "/incidents/Q1 "]
      }.each do |tool, (args, path)|
        expect(call(tool, **args)).to eq([true, "pagerduty #{path}returned HTTP 404: Not Found"])
      end
      token = approve("create_incident", { "service_id" => "PF9KMXH", "title" => "t" })
      expect(call("create_incident", context(token: token), service_id: "PF9KMXH", title: "t"))
        .to eq([true, "pagerduty /incidents returned HTTP 404: Not Found"])
      expect(a_request(:get, /pd\.test/).with(headers: { "Authorization" => "Token token=only-value" }))
        .to have_been_made.times(4)
    end
  end

  describe "Fleet::MCP::Pagerduty.from_env" do
    it "needs the API url and takes the output cap" do
      expect { Fleet::MCP::Pagerduty.from_env({}) }.to raise_error(ArgumentError, /PAGERDUTY_API_URL is required/)
      built = Fleet::MCP::Pagerduty.from_env({ "PAGERDUTY_API_URL" => "https://api.eu.pagerduty.com",
                                               "PAGERDUTY_MAX_BYTES" => "100" })
      expect(built.cap("z" * 200)).to start_with("z")
      expect(built.cap("z" * 200).bytesize).to be <= 100
      expect(Fleet::MCP::Pagerduty.from_env({ "PAGERDUTY_API_URL" => "https://pd.test" }).cap("z" * 20_000).bytesize)
        .to be <= described_class::DEFAULT_MAX_BYTES
    end
  end
end

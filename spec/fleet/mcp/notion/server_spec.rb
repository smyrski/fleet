# typed: false
# frozen_string_literal: true

require "fleet"
require "support/factories"

# A real subclass so sorbet-runtime's sig on `client:` accepts it; each method records its call.
class FakeNotionClient < Fleet::MCP::Notion::Client
  attr_reader :calls

  def initialize
    super(token: "fake")
    @calls = []
    @responses = {}
    @raise = nil
  end

  def respond_with(method, value)
    @responses[method] = value
  end

  def raise_with(error)
    @raise = error
  end

  %i[search get_page create_page append_children].each do |m|
    define_method(m) do |*args, **kwargs|
      raise @raise if @raise

      @calls << [m, args, kwargs]
      @responses.fetch(m)
    end
  end
end

RSpec.describe Fleet::MCP::Notion::Server do
  subject(:server) do
    described_class.new(client: client, templates: templates, databases: { "investigation" => "db1" },
                        platform: platform)
  end

  let(:client) { FakeNotionClient.new }
  let(:templates) { Fleet::MCP::Notion::Template.load_dir(File.expand_path("../../../../templates/notion", __dir__)) }
  let(:platform) { { "run_id" => "run_1", "run_url" => "https://fleet/runs/run_1" } }
  let(:fields) do
    { "title" => "OOM", "service" => "api", "severity" => "high", "summary" => "s", "impact" => "i",
      "timeline" => ["t"], "evidence" => ["e"], "actions_taken" => ["a"] }
  end

  define_method(:call) do |name, **args|
    tool = server.tools.find { |t| t.tool_name == name }
    res = tool.call(**args, server_context: nil)
    text = res.content.first[:text]
    parsed = text.start_with?("error:") ? nil : JSON.parse(text)
    [res.error?, parsed, text]
  end

  it "builds an MCP server exposing four tools" do
    expect(server.build).to be_a(MCP::Server)
    expect(server.tools.map(&:tool_name)).to eq(%w[search get_page create_writeup append_section])
    schema = server.tools[2].input_schema.to_h
    expect(schema[:properties][:template][:enum]).to eq(["investigation"])
  end

  it "searches within configured databases" do
    client.respond_with(:search, [{ "id" => "p1" }])
    error, parsed, = call("search", query: "oom", limit: 5)
    expect(error).to be(false)
    expect(parsed["results"]).to eq([{ "id" => "p1" }])
    expect(client.calls).to eq([[:search, ["oom"], { database_ids: ["db1"], limit: 5 }]])
  end

  it "fetches pages" do
    client.respond_with(:get_page, { "id" => "p1", "text" => "hi" })
    error, parsed, = call("get_page", page_id: "p1")
    expect(error).to be(false)
    expect(parsed["text"]).to eq("hi")
    expect(client.calls.first).to eq([:get_page, ["p1"], {}])
  end

  it "creates a write-up from a template and returns the page url" do
    client.respond_with(:create_page, { "id" => "p9", "url" => "https://notion.so/p9" })
    error, parsed, = call("create_writeup", template: "investigation", fields: fields)
    expect(error).to be(false)
    expect(parsed).to eq({ "url" => "https://notion.so/p9", "id" => "p9", "title" => "api: OOM" })
    _, _, kwargs = client.calls.first
    expect(kwargs[:database_id]).to eq("db1")
    expect(kwargs[:properties]["Run"]).to eq({ "url" => "https://fleet/runs/run_1" })
    expect(kwargs[:children].first["type"]).to eq("heading_2")
    # Over JSON-RPC the fields arrive with symbol keys.
    expect(call("create_writeup", template: "investigation", fields: fields.transform_keys(&:to_sym)).first)
      .to be(false)
  end

  it "returns validation errors to the model instead of writing" do
    error, _, text = call("create_writeup", template: "investigation", fields: fields.except("summary"))
    expect(client.calls).to be_empty
    expect(error).to be(true)
    expect(text).to eq("error: section 'summary' is required")
    expect(call("create_writeup", template: "nope", fields: fields)[2]).to include("unknown template")
    no_db = described_class.new(client: client, templates: templates, databases: {})
    expect { no_db.create_writeup(template: "investigation", fields: fields) }
      .to raise_error(Fleet::MCP::Notion::Template::ValidationError, /no database configured/)
  end

  it "surfaces Notion API errors as tool errors" do
    client.raise_with(Fleet::MCP::Notion::Client::Error.new("Notion 500: boom"))
    error, _, text = call("search", query: "x")
    expect(error).to be(true)
    expect(text).to eq("error: Notion 500: boom")
  end

  it "appends a section to an existing page" do
    client.respond_with(:append_children, 2)
    error, parsed, = call("append_section", page_id: "p1", template: "investigation", section: "follow_ups",
                                            content: ["x"])
    expect(error).to be(false)
    expect(parsed["appended_blocks"]).to eq(2)
    expect(client.calls.first[1].first).to eq("p1")
    bad = call("append_section", page_id: "p1", template: "zzz", section: "follow_ups", content: "x")
    expect(bad[2]).to include("unknown template")
  end

  describe "behind the mount, with the run's RunContext" do
    subject(:server) do
      described_class.new(client: nil, templates: templates, databases: { "investigation" => "db1" },
                          platform: platform, api: "https://notion.test/v1")
    end

    let(:credentials) { instance_double(Fleet::MCP::ServiceCredentials) }
    let(:plan) do
      Factories.run_plan(
        tools: [Factories.tool_schema(name: "notion__create_writeup", server: "notion", risk: "write",
                                      pinned_arguments: { "template" => "investigation" }),
                Factories.tool_schema(name: "notion__search", server: "notion"),
                Factories.tool_schema(name: "notion__get_page", server: "notion"),
                Factories.tool_schema(name: "notion__append_section", server: "notion", risk: "write")],
        credentials: [Fleet::Contracts::CredentialSpec.new(name: "notion-token", engine: "kv", path: "secret/n")],
        mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "notion", transport: "streamable", service: true,
                                                          credentials: ["notion-token"])]
      )
    end
    let(:context) do
      Fleet::MCP::RunContext.new(run_id: "run_7", server: "notion", plan: plan,
                                 call: Fleet::MCP::RunContext::CallInfo.new(id: "toolu_1"),
                                 store: Fleet::Registry::MemoryStore.new, credentials: credentials)
    end

    before do
      allow(credentials).to receive(:lease)
        .and_return(Fleet::MCP::Lease.new(name: "notion-token", engine: "kv", fields: { "token" => "run-notion" }))
    end

    define_method(:call_as_run) do |name, **args|
      tool = server.tools.find { |t| t.tool_name == name }
      res = tool.call(**args, server_context: Struct.new(:auth_info).new(context))
      [res.error?, res.content.first[:text]]
    end

    it "files the write-up with the run's leased token, as the run" do
      created = stub_request(:post, "https://notion.test/v1/pages")
                .with(headers: { "Authorization" => "Bearer run-notion" })
                .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                           body: { id: "p1", url: "https://notion.so/p1" }.to_json)
      error, text = call_as_run("create_writeup", template: "investigation", fields: fields)
      expect([error, JSON.parse(text)["url"]]).to eq([false, "https://notion.so/p1"])
      expect(created).to have_been_requested
    end

    it "checks every tool against the run's plan before calling Notion" do
      error, text = call_as_run("create_writeup", template: "postmortem", fields: fields)
      expect([error, text]).to eq([true, 'error: notion.create_writeup: template is pinned to "investigation" for ' \
                                         "this agent"])
      stub_request(:post, "https://notion.test/v1/search").to_return(status: 200, body: { results: [] }.to_json,
                                                                     headers: { "Content-Type" => "application/json" })
      expect(call_as_run("search", query: "x").first).to be(false)
      stub_request(:get, %r{https://notion.test/v1/(pages|blocks)/p1})
        .to_return(status: 200, body: { id: "p1",
                                        results: [] }.to_json, headers: { "Content-Type" => "application/json" })
      expect(call_as_run("get_page", page_id: "p1").first).to be(false)
      stub_request(:patch, "https://notion.test/v1/blocks/p1/children")
        .to_return(status: 200, body: { results: [{}] }.to_json, headers: { "Content-Type" => "application/json" })
      expect(call_as_run("append_section", page_id: "p1", template: "investigation", section: "follow_ups",
                                           content: ["x"]).first).to be(false)
    end

    it "refuses a call with no RunContext when it has no client of its own" do
      error, _, text = call("search", query: "x")
      expect([error, text]).to eq([true, "error: notion serves runs only, through the platform mount"])
    end
  end

  describe ".from_env" do
    it "builds from environment variables" do
      s = Fleet::MCP::Notion.from_env({ "NOTION_TOKEN" => "t", "NOTION_DATABASES" => '{"investigation":"db1"}',
                                        "FLEET_RUN_ID" => "run_1" })
      expect(s.templates.keys).to eq(["investigation"])
      expect(s.instance_variable_get(:@platform)).to eq({ "run_id" => "run_1" })
    end

    it "requires a token over stdio, and the databases behind the mount" do
      expect { Fleet::MCP::Notion.from_env({}) }.to raise_error(ArgumentError, /NOTION_TOKEN/)
      expect { Fleet::MCP::Notion.from_env({}, token_required: false) }
        .to raise_error(ArgumentError, /NOTION_DATABASES/)
      mounted = Fleet::MCP::Notion.from_env({ "NOTION_DATABASES" => "{}", "NOTION_API_URL" => "https://n.test" },
                                            token_required: false)
      expect(mounted.instance_variable_get(:@client)).to be_nil
      expect(mounted.instance_variable_get(:@api)).to eq("https://n.test")
    end
  end
end

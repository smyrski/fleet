# typed: false
# frozen_string_literal: true

require "fleet"
require "support/factories"

RSpec.describe Fleet::MCP::Loki do
  let(:loki) { described_class.new(url: "https://loki.test/", tenant: "payments", token: "tok", max_bytes: 200) }
  let(:now) { Time.utc(2026, 10, 31, 12, 0, 0) }
  let(:ns) { ->(time) { (time.to_r * 1_000_000_000).to_i.to_s } }
  let(:streams) do
    { data: { resultType: "streams", result: [
      { stream: { app: "api", level: "error" },
        values: [%w[1761912000000000000 boom], %w[1761912002000000000 later]] },
      { stream: { app: "web" }, values: [%w[1761912001000000000 mid]] },
      "junk"
    ] } }
  end
  let(:call_tool) do
    lambda do |name, arguments|
      request = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }
      JSON.parse(loki.server.handle_json(request.to_json))["result"]
    end
  end

  before { allow(Time).to receive(:now).and_return(now) }

  describe "#query" do
    it "runs query_range with defaults, tenant and bearer headers, and formats lines in time order" do
      stub = stub_request(:get, "https://loki.test/loki/api/v1/query_range")
             .with(query: { "query" => '{app="api"}', "start" => ns.call(now - 3600), "end" => ns.call(now),
                            "limit" => "100", "direction" => "backward" },
                   headers: { "X-Scope-OrgID" => "payments", "Authorization" => "Bearer tok" })
             .to_return(status: 200, body: streams.to_json)
      text = loki.query(query: '{app="api"}')
      expect(stub).to have_been_requested
      expect(text.lines.map(&:chomp)).to eq(
        ["2025-10-31T12:00:00.000Z {app=api,level=error} boom",
         "2025-10-31T12:00:01.000Z {app=web} mid",
         "2025-10-31T12:00:02.000Z {app=api,level=error} later"]
      )
    end

    it "accepts relative, unix and RFC3339 times and clamps the limit" do
      stub = stub_request(:get, "https://loki.test/loki/api/v1/query_range")
             .with(query: { "query" => "q", "start" => ns.call(now - 900), "end" => "1761912000", "limit" => "5000",
                            "direction" => "forward" })
             .to_return(status: 200, body: { data: { result: [] } }.to_json)
      expect(loki.query(query: "q", start: "15m", stop: "1761912000", limit: 9999, direction: "forward")).to eq("")
      expect(stub).to have_been_requested
      stub_request(:get, "https://loki.test/loki/api/v1/query_range")
        .with(query: hash_including("start" => ns.call(Time.utc(2026, 10, 30)), "end" => ns.call(now - 86_400)))
        .to_return(status: 200, body: { data: {} }.to_json)
      expect(loki.query(query: "q", start: "2026-10-30T00:00:00Z", stop: "1d")).to eq("")
      expect { loki.query(query: "q", start: "yesterday") }.to raise_error(described_class::Error, /invalid time/)
    end

    it "caps long output" do
      values = Array.new(20) { |i| ["#{1_761_912_000 + i}000000000", "x" * 30] }
      long = { data: { result: [{ stream: {}, values: values }] } }
      stub_request(:get, "https://loki.test/loki/api/v1/query_range").with(query: hash_including({}))
                                                                     .to_return(status: 200, body: long.to_json)
      text = loki.query(query: "q")
      expect(text.bytesize).to be < 300
      expect(text).to include("[truncated:")
    end

    it "wraps HTTP errors, bad JSON, non-object bodies and connection failures" do
      url = "https://loki.test/loki/api/v1/query_range"
      stub_request(:get, url).with(query: hash_including({})).to_return(status: 500, body: "nope")
      expect { loki.query(query: "q") }.to raise_error(described_class::Error, /HTTP 500: nope/)
      stub_request(:get, url).with(query: hash_including({})).to_return(status: 200, body: "{")
      expect { loki.query(query: "q") }.to raise_error(described_class::Error, /ParserError/)
      stub_request(:get, url).with(query: hash_including({})).to_return(status: 200, body: "[]")
      expect { loki.query(query: "q") }.to raise_error(described_class::Error, /non-object/)
      stub_request(:get, url).with(query: hash_including({})).to_raise(Errno::ECONNREFUSED)
      expect { loki.query(query: "q") }.to raise_error(described_class::Error, /ECONNREFUSED/)
    end
  end

  describe "#label_values" do
    it "lists values and validates the label name" do
      stub_request(:get, "https://loki.test/loki/api/v1/label/namespace/values")
        .with(query: { "start" => ns.call(now - 3600), "end" => ns.call(now) })
        .to_return(status: 200, body: { data: %w[payments web] }.to_json)
      expect(loki.label_values(name: "namespace")).to eq("payments\nweb")
      stub_request(:get, "https://loki.test/loki/api/v1/label/empty/values").with(query: hash_including({}))
                                                                            .to_return(status: 200, body: "{}")
      expect(loki.label_values(name: "empty")).to eq("")
      expect { loki.label_values(name: "bad name") }.to raise_error(described_class::Error, /invalid label/)
    end
  end

  describe "#labels" do
    it "lists label names in the range, optionally narrowed by a selector" do
      stub_request(:get, "https://loki.test/loki/api/v1/labels")
        .with(query: { "start" => ns.call(now - 3600), "end" => ns.call(now) },
              headers: { "X-Scope-OrgID" => "payments", "Authorization" => "Bearer tok" })
        .to_return(status: 200, body: { status: "success", data: %w[app namespace pod] }.to_json)
      expect(loki.labels).to eq("app\nnamespace\npod")
      stub_request(:get, "https://loki.test/loki/api/v1/labels")
        .with(query: { "query" => '{app="api"}', "start" => ns.call(now - 21_600), "end" => ns.call(now) })
        .to_return(status: 200, body: { data: nil }.to_json)
      expect(loki.labels(selector: '{app="api"}', start: "-6h", stop: "now")).to eq("")
    end
  end

  describe "#series" do
    it "lists matching streams with sorted labels, capped at the limit" do
      streams = [{ pod: "api-1", app: "api" }, { app: "api", pod: "api-2" }, "junk", { app: "api", pod: "api-3" }]
      stub = stub_request(:get, "https://loki.test/loki/api/v1/series")
             .with(query: { "start" => ns.call(now - 3600), "end" => ns.call(now),
                            "match" => ['{app="api"}', '{app="web"}'] })
             .to_return(status: 200, body: { status: "success", data: streams }.to_json)
      text = loki.series(match: ['{app="api"}', " ", '{app="web"}'], limit: 2)
      expect(stub).to have_been_requested
      expect(text.lines.map(&:chomp)).to eq(['{app="api", pod="api-1"}', '{app="api", pod="api-2"}',
                                             "... 1 more streams; narrow the selectors"])
      stub_request(:get, "https://loki.test/loki/api/v1/series").with(query: hash_including({}))
                                                                .to_return(status: 200, body: "{}")
      expect(loki.series(match: ["{a=\"b\"}"])).to eq("")
      expect { loki.series(match: [" "]) }.to raise_error(described_class::Error, /at least one stream selector/)
    end

    it "serves labels and series as MCP tools" do
      stub_request(:get, "https://loki.test/loki/api/v1/labels").with(query: hash_including({}))
                                                                .to_return(status: 200, body: { data: ["app"] }.to_json)
      stub_request(:get, "https://loki.test/loki/api/v1/series")
        .with(query: hash_including("match" => ['{app="api"}']))
        .to_return(status: 200, body: { data: [{ app: "api" }] }.to_json)
      expect(call_tool.call("labels", { selector: '{app="api"}' })["content"].first["text"]).to eq("app")
      expect(call_tool.call("series", { match: ['{app="api"}'], limit: 5 })["content"].first["text"])
        .to eq('{app="api"}')
    end
  end

  describe "#server" do
    it "exposes query and label_values as MCP tools and relays errors as tool errors" do
      stub_request(:get, "https://loki.test/loki/api/v1/label/app/values")
        .with(query: hash_including("end" => ns.call(now - 60)))
        .to_return(status: 200, body: { data: ["api"] }.to_json)
      expect(call_tool.call("label_values", { label: "app", end: "1m" })["content"].first["text"]).to eq("api")
      stub_request(:get, "https://loki.test/loki/api/v1/label/pod/values")
        .with(query: hash_including("query" => '{app="api"}'), headers: { "X-Scope-OrgID" => "other" })
        .to_return(status: 200, body: { data: ["api-1"] }.to_json)
      narrowed = call_tool.call("label_values", { label: "pod", selector: '{app="api"}', tenant: "other" })
      expect(narrowed["content"].first["text"]).to eq("api-1")
      stub_request(:get, "https://loki.test/loki/api/v1/query_range").with(query: hash_including("limit" => "3"))
                                                                     .to_return(status: 403, body: "denied")
      result = call_tool.call("query", { query: "q", limit: 3 })
      expect(result["isError"]).to be(true)
      expect(result["content"].first["text"]).to include("HTTP 403")
      listed = JSON.parse(loki.server.handle_json({ jsonrpc: "2.0", id: 2, method: "tools/list" }.to_json))
      expect(listed["result"]["tools"].map { |h| h["name"] }).to eq(%w[query label_values labels series])
    end
  end

  describe "behind the mount, with the run's RunContext" do
    let(:store) { Fleet::Registry::MemoryStore.new }
    let(:credentials) { instance_double(Fleet::MCP::ServiceCredentials) }
    let(:plan) do
      Factories.run_plan(
        tools: [Factories.tool_schema(name: "loki__query", server: "loki",
                                      pinned_arguments: { "tenant" => "payments" })],
        credentials: [Fleet::Contracts::CredentialSpec.new(name: "loki-token", engine: "kv", path: "secret/loki")],
        mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "loki", transport: "streamable", service: true,
                                                          credentials: ["loki-token"])]
      )
    end
    let(:context) do
      Fleet::MCP::RunContext.new(run_id: "run_1", server: "loki", plan: plan,
                                 call: Fleet::MCP::RunContext::CallInfo.new(id: "toolu_1"), store: store,
                                 credentials: credentials)
    end

    define_method(:call_as_run) do |name, arguments|
      request = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }
      JSON.parse(loki.server.handle_json(request.to_json, auth_info: context))["result"]
    end

    it "queries with the run's leased credential and pinned tenant, never the server's own token" do
      lease = Fleet::MCP::Lease.new(name: "loki-token", engine: "kv", fields: { "token" => "run-secret" })
      allow(credentials).to receive(:lease).and_return(lease)
      stub = stub_request(:get, "https://loki.test/loki/api/v1/query_range")
             .with(query: hash_including({})).to_return(status: 200, body: streams.to_json)
      result = call_as_run("query", { query: '{app="api"}', tenant: "payments" })
      expect(result["isError"]).to be_falsey
      expect(stub.with(headers: { "Authorization" => "Bearer run-secret", "X-Scope-OrgID" => "payments" }))
        .to have_been_requested
      expect(credentials).to have_received(:lease).with("run_1", plan.credentials.first)
    end

    it "refuses a call outside the run's plan as a tool error, before leasing anything" do
      allow(credentials).to receive(:lease)
      wrong = call_as_run("query", { query: "q", tenant: "other" })
      expect(wrong["isError"]).to be(true)
      expect(wrong["content"].first["text"]).to eq('loki.query: tenant is pinned to "payments" for this agent')
      ungiven = call_as_run("label_values", { label: "app" })
      expect(ungiven["content"].first["text"]).to eq("run run_1 may not call loki.label_values")
      expect(credentials).not_to have_received(:lease)
    end

    it "relays a lease it could not make as a tool error" do
      allow(credentials).to receive(:lease).and_raise(Fleet::MCP::Lease::Error, "run run_1 has no tool token")
      result = call_as_run("query", { query: "q", tenant: "payments" })
      expect([result["isError"], result["content"].first["text"]]).to eq([true, "run run_1 has no tool token"])
    end

    it "sends no bearer when the run's plan binds the server no credential" do
      unbound = Fleet::Contracts::RunPlan.from_hash(plan.to_h.merge("mcp_servers" => []))
      ctx = Fleet::MCP::RunContext.new(run_id: "run_1", server: "loki", plan: unbound,
                                       call: Fleet::MCP::RunContext::CallInfo.new, store: store,
                                       credentials: credentials)
      auth = loki.auth(Struct.new(:auth_info).new(ctx), "query", { query: "q", tenant: "payments" })
      expect([auth.tenant, auth.token]).to eq(["payments", nil])
      expect(auth.inspect).to include("[REDACTED]")
      expect(auth.to_s).to eq(auth.inspect)
    end
  end

  describe ".from_env" do
    it "reads LOKI_* variables and requires the url" do
      env = { "LOKI_URL" => "http://loki:3100", "LOKI_TENANT" => "t", "LOKI_MAX_BYTES" => "10" }
      server = described_class.from_env(env)
      stub_request(:get, "http://loki:3100/loki/api/v1/label/a/values")
        .with(query: hash_including({})) do |req|
          req.headers["X-Scope-Orgid"] == "t" && !req.headers.key?("Authorization")
        end
        .to_return(status: 200, body: { data: ["x" * 20] }.to_json)
      expect(server.label_values(name: "a")).to include("[truncated")
      expect { described_class.from_env({}) }.to raise_error(described_class::Error, /LOKI_URL/)
      plain = described_class.from_env({ "LOKI_URL" => "http://loki:3100" })
      stub_request(:get, "http://loki:3100/loki/api/v1/label/b/values")
        .with(query: hash_including({})) { |req| !req.headers.key?("X-Scope-Orgid") }
        .to_return(status: 200, body: { data: ["y"] }.to_json)
      expect(plain.label_values(name: "b")).to eq("y")
    end
  end
end

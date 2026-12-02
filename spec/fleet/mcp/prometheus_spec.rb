# typed: false
# frozen_string_literal: true

require "fleet"
require "support/factories"

RSpec.describe Fleet::MCP::Prometheus do
  let(:prom) { described_class.new(url: "https://prom.test/prometheus/", tenant: "fleet", token: "tok") }
  let(:api) { "https://prom.test/prometheus/api/v1" }
  let(:now) { Time.utc(2026, 11, 13, 12, 0, 0) }
  let(:t0) { now.to_i }
  let(:scope) { described_class::Scope.parse('namespace="payments"') }
  let(:ok) { ->(data, extra = {}) { { status: 200, body: { status: "success", data: data }.merge(extra).to_json } } }
  let(:call_tool) do
    lambda do |name, arguments, context = nil|
      request = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }
      JSON.parse(prom.server.handle_json(request.to_json, auth_info: context))["result"]
    end
  end

  before { allow(Time).to receive(:now).and_return(now) }

  describe "#query" do
    it "evaluates an instant query with the tenant and bearer, as a compact table with warnings first" do
      vector = { resultType: "vector", result: [{ metric: { __name__: "up", job: "api" }, value: [t0, "1"] }] }
      stub = stub_request(:get, "#{api}/query")
             .with(query: { "query" => "up", "timeout" => "25s" },
                   headers: { "X-Scope-OrgID" => "fleet", "Authorization" => "Bearer tok" })
             .to_return(ok.call(vector, warnings: ["partial response"], infos: ["metric might not be a counter"]))
      expect(prom.query(query: "up")).to eq(<<~TEXT.chomp)
        warning: partial response
        info: metric might not be a counter
        vector: 1 series at 2026-11-13T12:00:00Z
        1  up{job="api"}
      TEXT
      expect(stub).to have_been_requested
      stub_request(:get, "#{api}/query").with(query: hash_including("time" => (t0 - 900).to_s))
                                        .to_return(ok.call({ resultType: "scalar", result: [t0 - 900, "3"] }))
      expect(prom.query(query: "3", time: "15m")).to eq("scalar at 2026-11-13T11:45:00Z: 3")
      stub_request(:get, "#{api}/query").with(query: hash_including("time" => "1762992000"))
                                        .to_return(ok.call({ resultType: "string", result: [1_762_992_000, "s"] }))
      expect(prom.query(query: '"s"', time: "1762992000.5")).to eq("string at 2025-11-13T00:00:00Z: s")
    end

    it "returns Prometheus' error text for a PromQL error and refuses a query outside the scope" do
      error = { status: "error", errorType: "bad_data", error: "1:4: parse error: unexpected }" }
      stub_request(:get, "#{api}/query").with(query: hash_including({})).to_return(status: 400, body: error.to_json)
      expect { prom.query(query: "up}") }
        .to raise_error(described_class::Error, "prometheus bad_data (HTTP 400): 1:4: parse error: unexpected }")
      expect { prom.query(query: "up", scope: scope) }.to raise_error(described_class::Scope::Error, /up has no/)
    end
  end

  describe "#query_range" do
    it "picks a step for about 60 points by default and prints the grid" do
      result = { resultType: "matrix", result: [{ metric: { pod: "a" }, values: [[t0 - 3600, "1"], [t0, "2"]] }] }
      stub = stub_request(:get, "#{api}/query_range")
             .with(query: { "query" => 'up{namespace="payments"}', "start" => (t0 - 3600).to_s, "end" => t0.to_s,
                            "step" => "120", "timeout" => "25s" })
             .to_return(ok.call(result))
      text = prom.query_range(query: 'up{namespace="payments"}', scope: scope)
      expect(stub).to have_been_requested
      expect(text.lines.first).to start_with("matrix: 1 series, 31 points from 2026-11-13T11:00:00Z")
      expect(text.lines.last).to eq("    1 #{(['-'] * 29).join(' ')} 2")
    end

    it "keeps a given step, widens one that gives too many points, and refuses a bad step or range" do
      stub_request(:get, "#{api}/query_range").with(query: hash_including("step" => "30"))
                                              .to_return(ok.call({ resultType: "matrix", result: [] }))
      expect(prom.query_range(query: "up", step: "30s")).to eq("matrix: no series")
      stub_request(:get, "#{api}/query_range").with(query: hash_including("step" => "7200"))
                                              .to_return(status: 200, body: { status: "success", data: nil }.to_json)
      expect(prom.query_range(query: "up", start: "2026-10-30T12:00:00Z", stop: "now", step: "1m"))
        .to eq("step widened from 60s to 7200s to keep at most 250 points per series\nmatrix: no series")
      expect do
        prom.query_range(query: "up", step: "fast")
      end.to raise_error(described_class::Times::Error, /invalid step/)
      expect { prom.query_range(query: "up", step: "0") }.to raise_error(described_class::Times::Error, /invalid step/)
      expect { prom.query_range(query: "up", start: "now") }.to raise_error(described_class::Error, /must be after/)
    end
  end

  describe "#alerts" do
    let(:alerts) do
      { alerts: [
        { labels: { alertname: "Crash", severity: "critical", namespace: "payments" }, state: "firing",
          activeAt: "2026-11-13T11:00:00Z", value: "3" },
        { labels: { alertname: "Disk", severity: "warning", namespace: "infra" }, state: "firing",
          activeAt: "2026-11-13T10:00:00Z", value: "1" },
        { labels: { alertname: "Slow", namespace: "payments" }, state: "pending", activeAt: "2026-11-13T11:30:00Z",
          value: "1" },
        { labels: nil, state: "firing" }, "junk"
      ] }
    end

    before { stub_request(:get, "#{api}/alerts").to_return(ok.call(alerts)) }

    it "lists firing alerts by default, filtered by exact labels and the scope" do
      expect(prom.alerts(labels: { severity: "critical" }).lines.map(&:chomp))
        .to eq(["alerts: 1 firing",
                'firing since 2026-11-13T11:00:00Z  Crash  severity=critical  {namespace="payments"}  value=3'])
      expect(prom.alerts(state: "all", scope: scope)).to start_with("alerts: 1 firing, 1 pending")
      expect(prom.alerts(state: "pending", labels: { alertname: "Crash" })).to eq("no pending alerts match")
      expect(prom.alerts(state: "all", labels: { alertname: "None" })).to eq("no alerts match")
    end
  end

  describe "#rules" do
    let(:groups) do
      { groups: [
        { name: "payments", file: "p.yaml", interval: 30, rules: [
          { type: "alerting", name: "CrashLooping", query: "increase(restarts[10m]) > 3", duration: 0, health: "ok",
            alerts: [{ labels: { namespace: "payments" } }, { labels: { namespace: "infra" } }, "junk"] },
          { type: "alerting", name: "Scoped", query: 'up{namespace="payments"} == 0', health: "ok" },
          { type: "recording", name: "job:up:sum", query: "sum(up)", health: "ok" }, "junk"
        ] },
        { name: "infra", file: "i.yaml", interval: 60, rules: [{ type: "alerting", name: "Disk", query: "disk" }] }
      ] }
    end

    it "lists rules by type and name, and in a scope those whose expression or alerts carry it" do
      stub_request(:get, "#{api}/rules").to_return(ok.call(groups))
      all = prom.rules
      expect(all).to include("record job:up:sum", "group infra (i.yaml, every 60s)")
      expect(prom.rules(name: "CRASH")).to include("alert CrashLooping [inactive, 3 active]")
      expect(prom.rules(name: "infra")).to start_with("group infra")
      scoped = prom.rules(scope: scope)
      expect(scoped).to include("alert CrashLooping [inactive, 1 active]", "alert Scoped")
      expect(scoped).not_to include("job:up:sum", "Disk")
      stub_request(:get, "#{api}/rules").with(query: { "type" => "record" }).to_return(ok.call(groups))
      expect(prom.rules(type: "record").lines.map(&:chomp))
        .to eq(["group payments (p.yaml, every 30s)", "  record job:up:sum", "    expr: sum(up)"])
      expect(prom.rules(type: "record", name: "nothing")).to eq("no rules match")
      stub_request(:get, "#{api}/rules").with(query: { "type" => "alert" }).to_return(ok.call(groups))
      expect(prom.rules(type: "alert")).not_to include("record")
    end
  end

  describe "#targets" do
    let(:targets) do
      { activeTargets: [
        { scrapePool: "pods", scrapeUrl: "http://a/metrics", labels: { job: "kubernetes-pods", namespace: "payments" },
          health: "up", lastScrape: "2026-11-13T12:00:00Z" },
        { scrapePool: "pods", scrapeUrl: "http://b/metrics", labels: { job: "kubernetes-pods", namespace: "infra" },
          health: "down", lastScrape: "2026-11-13T12:00:00Z", lastError: "connection refused" }, "junk"
      ] }
    end

    before { stub_request(:get, "#{api}/targets").with(query: { "state" => "active" }).to_return(ok.call(targets)) }

    it "summarizes health per pool and lists unhealthy targets, or those of a given health" do
      expect(prom.targets).to include("targets: 1 down, 1 up in 1 pools", "DOWN  pods  http://b/metrics")
      expect(prom.targets(pool: "kubernetes-pods", health: "up")).to include("UP  pods  http://a/metrics")
      expect(prom.targets(health: "any").lines.size).to eq(4)
      expect(prom.targets(scope: scope)).to eq("targets: 1 up in 1 pools\npool pods: 1 up")
      expect(prom.targets(pool: "node")).to eq("no targets match")
    end
  end

  describe "#series" do
    it "lists series for selectors, capped at the limit" do
      stub = stub_request(:get, "#{api}/series")
             .with(query: { "match" => ["up", 'down{a="b"}'], "start" => (t0 - 3600).to_s, "end" => t0.to_s,
                            "limit" => "3" })
             .to_return(ok.call([{ __name__: "up", job: "a" }, { __name__: "up", job: "b" }, { __name__: "up" }]))
      expect(prom.series(match: ["up", " ", 'down{a="b"}'], limit: 2).lines.map(&:chomp))
        .to eq(['up{job="a"}', 'up{job="b"}', "... more not shown; narrow the match selectors or the time range"])
      expect(stub).to have_been_requested
      expect { prom.series(match: []) }.to raise_error(described_class::Error, /at least one match selector/)
    end

    it "lists label names and values, scoped by the matcher when there are no selectors" do
      stub_request(:get, "#{api}/labels")
        .with(query: hash_including("match" => ['{namespace="payments"}'], "limit" => "101"))
        .to_return(ok.call(%w[__name__ job namespace]))
      expect(prom.series(what: "label_names", scope: scope)).to eq("__name__\njob\nnamespace")
      stub_request(:get, "#{api}/label/__name__/values").with(query: hash_including({})).to_return(ok.call([]))
      expect(prom.series(what: "label_values", label: "__name__", limit: 5000)).to eq("none found")
      expect do
        prom.series(what: "label_values", label: "bad-name")
      end.to raise_error(described_class::Error, /label name/)
      expect { prom.series(what: "nope") }.to raise_error(described_class::Error, /what must be/)
      expect { prom.series(match: ["up"], scope: scope) }.to raise_error(described_class::Scope::Error)
      stub_request(:get, "#{api}/series").with(query: hash_including("match" => ['up{namespace="payments"}']))
                                         .to_return(ok.call([{ __name__: "up", namespace: "payments" }]))
      expect(prom.series(match: ['up{namespace="payments"}'], scope: scope)).to eq('up{namespace="payments"}')
    end
  end

  describe "output and transport" do
    it "caps long output at a line, and reports transport failures and odd bodies" do
      small = described_class.new(url: "http://prom.test", max_bytes: 60)
      rows = Array.new(5) { |i| { __name__: "metric_number_#{i}" } }
      stub_request(:get, "http://prom.test/api/v1/series").with(query: hash_including({})).to_return(ok.call(rows))
      text = small.series(match: ["up"])
      expect(text.lines.first(3).map(&:chomp)).to eq(%w[metric_number_0{} metric_number_1{} metric_number_2{}])
      expect(text.lines.last).to eq("[truncated: 89 bytes total; aggregate, narrow the selector or shorten the range]")
      tiny = described_class.new(url: "http://prom.test", max_bytes: 5)
      expect(tiny.series(match: ["up"])).to start_with("metri\n[truncated:")

      stub_request(:get, "http://prom.test/api/v1/alerts").to_return(status: 502, body: "bad gateway")
      expect { small.alerts }.to raise_error(described_class::Error, "prometheus returned HTTP 502: bad gateway")
      stub_request(:get, "http://prom.test/api/v1/rules").to_return(status: 503, body: { error: "busy" }.to_json)
      expect { small.rules }.to raise_error(described_class::Error, "prometheus error (HTTP 503): busy")
      stub_request(:get, "http://prom.test/api/v1/targets").with(query: hash_including({})).to_return(body: "[]")
      expect { small.targets }.to raise_error(described_class::Error, /not a JSON object/)
      stub_request(:get, "http://prom.test/api/v1/query").with(query: hash_including({})).to_raise(Errno::ECONNREFUSED)
      expect { small.query(query: "up") }.to raise_error(described_class::Error, /request failed: Errno::ECONNREFUSED/)
    end
  end

  describe "#server" do
    it "serves every tool and relays errors as tool errors" do
      listed = JSON.parse(prom.server.handle_json({ jsonrpc: "2.0", id: 2, method: "tools/list" }.to_json))
      expect(listed.dig("result", "tools").map do |t|
        t["name"]
      end).to eq(%w[query query_range alerts rules targets series])
      stub_request(:get, %r{#{api}/}).to_return(ok.call({ resultType: "vector", result: [] }))
      calls = { "query" => { query: "up", time: "now" },
                "query_range" => { query: "up", start: "2h", end: "1h", step: "5m" },
                "alerts" => { state: "all", labels: { a: "b" } }, "rules" => { type: "alert", name: "x" },
                "targets" => { pool: "p", health: "down" },
                "series" => { match: ["up"], what: "series", label: "job", start: "1h", end: "now", limit: 3 } }
      calls.each { |name, args| expect(call_tool.call(name, args)["isError"]).to be_falsey, name }
      bad = call_tool.call("query", { query: "up", matcher: "namespace" })
      expect([bad["isError"],
              bad.dig("content", 0, "text")]).to eq([true, 'matcher must look like namespace="payments", ' \
                                                           'got "namespace"'])
      expect(call_tool.call("query", { query: "up", matcher: " " })["isError"]).to be_falsey
      expect(call_tool.call("series", { what: "label_names" })["isError"]).to be_falsey
      expect(call_tool.call("query", { query: "up", time: "soon" }).dig("content", 0,
                                                                        "text")).to include("invalid time")
    end
  end

  describe ".from_env" do
    it "reads PROMETHEUS_* variables and requires the url" do
      expect { described_class.from_env({}) }.to raise_error(described_class::Error, /PROMETHEUS_URL/)
      basic = described_class.from_env("PROMETHEUS_URL" => "http://prom:9090", "PROMETHEUS_USERNAME" => "u",
                                       "PROMETHEUS_PASSWORD" => "p", "PROMETHEUS_MAX_BYTES" => "100")
      stub_request(:get, "http://prom:9090/api/v1/alerts")
        .with(headers: { "Authorization" => "Basic #{Base64.strict_encode64('u:p')}" }) do |req|
          !req.headers.key?("X-Scope-Orgid")
        end
        .to_return(ok.call({ alerts: [] }))
      expect(basic.alerts).to eq("no firing alerts match")
      plain = described_class.from_env("PROMETHEUS_URL" => "http://prom:9090", "PROMETHEUS_TENANT" => "t")
      stub_request(:get, "http://prom:9090/api/v1/rules")
        .with(headers: { "X-Scope-OrgID" => "t" }) { |req| !req.headers.key?("Authorization") }
        .to_return(ok.call({ groups: [] }))
      expect(plain.rules).to eq("no rules match")
    end
  end

  describe "behind the mount, with the run's RunContext" do
    let(:store) { Fleet::Registry::MemoryStore.new }
    let(:credentials) { instance_double(Fleet::MCP::ServiceCredentials) }
    let(:plan) do
      Factories.run_plan(
        tools: %w[query alerts].map do |tool|
          Factories.tool_schema(name: "prometheus__#{tool}", server: "prometheus", pinned_arguments: pins)
        end,
        credentials: [Fleet::Contracts::CredentialSpec.new(name: "prom", engine: "kv", path: "secret/prom",
                                                           inject: { "PROMETHEUS_TOKEN" => "api_key" })],
        mcp_servers: [Fleet::Contracts::McpServerSpec.new(name: "prometheus", transport: "streamable", service: true,
                                                          credentials: ["prom"])]
      )
    end

    define_method(:pins) { { "tenant" => "payments", "matcher" => 'namespace="payments"' } }
    define_method(:context) { context_for(plan) }

    define_method(:context_for) do |run_plan|
      Fleet::MCP::RunContext.new(run_id: "run_1", server: "prometheus", plan: run_plan,
                                 call: Fleet::MCP::RunContext::CallInfo.new(id: "toolu_1"), store: store,
                                 credentials: credentials)
    end

    define_method(:lease) do |fields|
      Fleet::MCP::Lease.new(name: "prom", engine: "kv", fields: fields, inject: { "PROMETHEUS_TOKEN" => "api_key" })
    end

    it "queries with the run's leased bearer, pinned tenant and matcher, never the server's own token" do
      allow(credentials).to receive(:lease).and_return(lease({ "token" => "run-secret" }))
      stub = stub_request(:get, "#{api}/query").with(query: hash_including({}))
                                               .to_return(ok.call({ resultType: "vector", result: [] }))
      result = call_tool.call("query", { query: 'up{namespace="payments"}' }.merge(pins), context)
      expect(result["isError"]).to be_falsey
      expect(a_request(:get, "#{api}/query").with(query: hash_including({}),
                                                  headers: { "Authorization" => "Bearer run-secret",
                                                             "X-Scope-OrgID" => "payments" })).to have_been_made
      expect(stub).to have_been_requested
      expect(credentials).to have_received(:lease).with("run_1", plan.credentials.first)
      outside = call_tool.call("query", { query: "up" }.merge(pins), context)
      expect([outside["isError"], outside.dig("content", 0, "text")])
        .to eq([true, 'up has no namespace="payments" matcher; every selector must carry it'])
    end

    it "uses basic auth or the inject-mapped key of a kv secret" do
      stub_request(:get, "#{api}/alerts").to_return(ok.call({ alerts: [] }))
      allow(credentials).to receive(:lease).and_return(lease({ "username" => "u", "password" => "p" }))
      call_tool.call("alerts", pins, context)
      expect(a_request(:get,
                       "#{api}/alerts").with(headers: { "Authorization" => "Basic #{Base64.strict_encode64('u:p')}" }))
        .to have_been_made
      allow(credentials).to receive(:lease).and_return(lease({ "api_key" => "k", "other" => "x" }))
      call_tool.call("alerts", pins, context)
      expect(a_request(:get, "#{api}/alerts").with(headers: { "Authorization" => "Bearer k" })).to have_been_made
    end

    it "refuses a call outside the plan before leasing, and calls without auth when no credential is bound" do
      allow(credentials).to receive(:lease)
      unpinned = call_tool.call("query", { query: "up", tenant: "payments" }, context)
      expect(unpinned.dig("content", 0, "text")).to eq("prometheus.query: matcher is pinned to " \
                                                       "\"namespace=\\\"payments\\\"\" for this agent")
      expect(call_tool.call("rules", {}, context).dig("content", 0, "text"))
        .to eq("run run_1 may not call prometheus.rules")
      expect(credentials).not_to have_received(:lease)

      unbound = Fleet::Contracts::RunPlan.from_hash(plan.to_h.merge("mcp_servers" => []))
      auth = prom.auth(Struct.new(:auth_info).new(context_for(unbound)), "alerts", pins.transform_keys(&:to_sym))
      expect([auth.tenant, auth.token, auth.username]).to eq(["payments", nil, nil])
      expect(auth.inspect).to eq("#<Fleet::MCP::Prometheus::Auth tenant=payments [REDACTED]>")
      expect(auth.to_s).to eq(auth.inspect)
    end
  end
end

# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "vault"
require "yaml"

# The prometheus platform tool service end to end (ADR-0011 §2, design §9.2), with dev Vault
# (FLEET_E2E_VAULT=1), and Loki's `labels` and `series`.
#
# The e2e-prom agent calls every prometheus read tool through the stack's Rails mount, which
# leases the run's kv credential with the run's tool token and presents it to the fake
# Prometheus (spec/e2e/support/fake_prometheus.rb) with the agent's pinned tenant. The agent
# also pins `matcher: namespace="payments"`: alerts and targets of other namespaces are
# filtered out, and a query without the matcher is refused by the service before it reaches
# Prometheus. A big vector comes back capped by the service, and a PromQL parse error comes
# back as a tool error carrying Prometheus' message. The agent then lists Loki label names and
# streams through the loki mount, and the shell shows it holds none of the credentials.
RSpec.describe "Prometheus tool service end to end", :e2e do
  let(:suffix) { SecureRandom.hex(3) }
  let(:vault) { Vault::Client.new(address: stack.vault_url, token: "root") }
  let(:agent_name) { "e2e-prom-#{suffix}" }
  let(:secrets) { { "prometheus" => "prom-#{SecureRandom.hex(12)}", "loki" => "loki-#{SecureRandom.hex(12)}" } }
  let(:gate) { "prom-#{suffix}" }
  let(:prom) { E2E::ToolServices.prometheus }
  let(:loki) { E2E::ToolServices.loki }

  before { skip "tool services lease with the run's tool token: run with FLEET_E2E_VAULT=1" unless stack.vault? }

  it "reads metrics, alerts, rules, targets and series through the mount with the run's leased credential" do
    secrets.each do |service, value|
      vault.logical.write("secret/data/fleet/e2e/#{agent_name}/#{service}", data: { "token" => value })
    end
    deploy_agent(agent_dir)
    fake_llm.load(script)
    seen = { prom: prom.requests.size, loki: loki.requests.size }
    reply = gateway.start_run("e2e", agent_name, { "text" => "triage the checkout alert" })
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")
    fake_llm.wait_for_requests(script["responses"].size) # held on the last turn, the run's tokens alive

    # Every upstream call carried the run's leased credential and the pinned tenant; the
    # query without the matcher never left the control plane.
    upstream = prom.requests.drop(seen[:prom])
    expect(upstream.map do |r|
      [r.authorization, r.tenant]
    end.uniq).to eq([["Bearer #{secrets['prometheus']}", "e2e-prom"]])
    expect(upstream.map(&:path).uniq).to contain_exactly("/api/v1/query", "/api/v1/query_range", "/api/v1/alerts",
                                                         "/api/v1/rules", "/api/v1/targets", "/api/v1/series")
    expect(upstream.map { |r| r.query["query"] }).not_to include("up")
    range = upstream.find { |r| r.path == "/api/v1/query_range" }.query
    expect(Integer(range["end"]) - Integer(range["start"])).to eq(6 * 3600)
    expect(range["step"]).to eq("120") # 1m asked for 6h would be 361 points; widened to stay under 250
    expect(upstream.find { |r| r.path == "/api/v1/series" }.query["match[]"]).to eq('up{namespace="payments"}')

    results = tool_results(run_id)
    expect(results.fetch("prometheus__query").first).to include("vector: 3 series", 'pod="checkout-7d9f8c6b5-p9r2m"')
    expect(results.fetch("prometheus__query_range").first)
      .to include("step widened from 60s to 120s", "matrix: 2 series, 181 points")
    alerts = results.fetch("prometheus__alerts").first
    expect(alerts).to include("alerts: 1 firing", "KubePodCrashLooping", "summary: Pod payments/checkout")
    expect(alerts).not_to include("NodeDiskPressure") # infra, outside the pinned matcher
    targets = results.fetch("prometheus__targets").first
    expect(targets).to include("targets: 1 down, 1 up in 1 pools", "DOWN  kubernetes-pods", "connection refused")
    expect(targets).not_to include("node")
    expect(results.fetch("prometheus__series").first.lines.size).to eq(3)
    expect(results.fetch("prometheus__rules").first).to include("alert KubePodCrashLooping [firing, 1 active] for 300s")

    # The big vector is capped by the service, below the sandbox's own cap, so nothing is
    # spilled to a read_more ref; the parse error and the out-of-scope query are tool errors.
    _, big, parse_error, outside = results.fetch("prometheus__query")
    expect(big).to include("vector: 3000 series", "[truncated:")
    expect(big.bytesize).to be <= 32_768 + 200
    expect(parse_error).to include("prometheus bad_data (HTTP 400): 1:", "parse error: unclosed left parenthesis")
    expect(outside).to include('up has no namespace="payments" matcher')
    statuses = audit_events(run_id).select { |e| e.kind == "tool_call" && e.detail["name"] == "prometheus__query" }
                                   .map { |e| [e.detail["result_status"], e.detail["result_ref"]] }
    expect(statuses).to eq([["ok", nil], ["ok", nil], ["error", nil], ["error", nil]])

    # Loki labels and series through the loki mount, with its own leased credential.
    discovery = loki.requests.drop(seen[:loki])
    expect(discovery.map { |r| [r.path, r.authorization, r.tenant] })
      .to eq([["/loki/api/v1/labels", "Bearer #{secrets['loki']}", "e2e-prom"],
              ["/loki/api/v1/series", "Bearer #{secrets['loki']}", "e2e-prom"]])
    expect(discovery.last.query["match[]"]).to eq('{namespace="e2e"}')
    expect(results.fetch("loki__labels").first).to eq("app\ne2e_label\nnamespace")
    expect(results.fetch("loki__series").first).to eq('{app="e2e", namespace="e2e", pod="e2e-0"}')

    # The shell holds none of it, and no secret reached the transcript.
    expect(results.fetch("shell").first).to include("prom=none loki=none vault=none")
    expect(transcript(run_id).map(&:content).join).not_to include(*secrets.values)

    fake_llm.open_gate(gate)
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
  end

  # ---- helpers

  # Tool results by tool name, in call order.
  define_method(:tool_results) do |run_id|
    messages = transcript(run_id)
    names = messages.flat_map(&:tool_calls).to_h { |call| [call.id, call.name] }
    messages.select { |m| m.role == "tool" }.group_by { |m| names[m.tool_call_id] }.transform_values do |list|
      list.map(&:content)
    end
  end

  define_method(:agent_dir) do
    dir = File.join(stack.work_dir, "toolsvc", agent_name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(File.expand_path("fixtures/tool_services/agents/e2e-prom", __dir__), dir)
    path = File.join(dir, "agent.yaml")
    agent = YAML.safe_load_file(path)
    agent["metadata"]["name"] = agent_name
    services = { "prom-token" => "prometheus", "loki-token" => "loki" }
    agent["spec"]["credentials"].each do |credential|
      credential["path"] = "secret/fleet/e2e/#{agent_name}/#{services.fetch(credential['name'])}"
    end
    File.write(path, YAML.dump(agent))
    dir
  end

  define_method(:step) do |after, result, tool, arguments|
    match = { "tool" => after }
    match["tool_result"] = result unless result.nil?
    { "match" => match, "tool_calls" => [{ "name" => tool, "arguments" => arguments }] }
  end

  define_method(:script) do
    shell = 'echo "prom=${PROMETHEUS_TOKEN:-none} loki=${LOKI_TOKEN:-none} vault=${VAULT_TOKEN:-none}"'
    rate = 'sum by (pod) (rate(http_requests_total{namespace="payments",code=~"5.."}[5m]))'
    { "name" => "prometheus-tool-service",
      "responses" => [
        { "match" => { "contains" => "Trigger source" }, "text" => "Checking the error rate.",
          "tool_calls" => [{ "name" => "prometheus__query", "arguments" => { "query" => rate } }] },
        step("prometheus__query", "vector: 3 series", "prometheus__query_range",
             { "query" => 'up{namespace="payments"}', "start" => "6h", "step" => "1m" }),
        step("prometheus__query_range", "matrix:", "prometheus__alerts", {}),
        step("prometheus__alerts", "KubePodCrashLooping", "prometheus__targets", {}),
        step("prometheus__targets", "targets:", "prometheus__series", { "match" => ['up{namespace="payments"}'] }),
        step("prometheus__series", "up{", "prometheus__rules", { "type" => "alert" }),
        step("prometheus__rules", "group payments.rules", "prometheus__query",
             { "query" => 'e2e_big_metric{namespace="payments"}' }),
        step("prometheus__query", "[truncated:", "prometheus__query",
             { "query" => 'sum(rate(http_requests_total{namespace="payments"}[5m])' }),
        step("prometheus__query", "parse error", "prometheus__query", { "query" => "up" }),
        step("prometheus__query", "every selector must carry it", "loki__labels", {}),
        step("loki__labels", "e2e_label", "loki__series", { "match" => ['{namespace="e2e"}'] }),
        step("loki__series", "e2e-0", "shell", { "command" => shell }),
        { "match" => { "tool" => "shell", "tool_result" => "prom=" }, "hold" => gate, "text" => "Done." }
      ] }
  end
end

# typed: false
# frozen_string_literal: true

# OpenTelemetry tracing end to end (design §17): one run through the real gateway, brain,
# control and sandbox processes, every one exporting to the fake OTLP receiver
# (lib/fleet/testing/fake_otlp.rb). The run is one connected trace from the gateway's
# admission through the workflow and its activities to the sandbox's tool execution and
# the MCP request it makes, with GenAI attributes on the model call and nothing secret, and
# no transcript content, in any attribute.
RSpec.describe "OpenTelemetry tracing end to end", :e2e do
  before { deploy_agent("e2e-echo") }

  # Values that must never reach an exporter: provider keys, Slack and webhook secrets, the
  # SIEM and UI proxy tokens, the IRSA web identity token, and the run's own transcript.
  let(:secrets) do
    ["fake-e2e-key", E2E::Stack::SLACK_BOT_TOKEN, E2E::Stack::SLACK_SIGNING_SECRET, E2E::Stack::UI_PROXY_SECRET,
     E2E::Observability::SIEM_TOKEN, E2E::IRSA::TOKEN, "Bearer ",
     *E2E::Stack::WEBHOOK_SECRETS.values_at("alertmanager", "grafana", "generic", "api", "database")]
  end
  let(:transcript_canaries) do
    %w[otel-trigger-canary otel-argument-canary OTEL-ARGUMENT-CANARY otel-model-canary otel-answer-canary]
  end

  # Every span of the trace has its parent in the trace, up to the one root.
  define_method(:connected?) do |trace|
    ids = trace.to_set { |s| s["span_id"] }
    roots = trace.select { |s| s["parent_span_id"].empty? }
    roots.size == 1 && trace.all? { |s| s["parent_span_id"].empty? || ids.include?(s["parent_span_id"]) }
  end

  # A request the sandbox's scripts MCP server served (its activities are server spans too).
  define_method(:scripts_request?) do |span|
    span["service"] == "fleet-sandbox" && span["name"] == "POST" && span["attributes"]["url.path"] == "/mcp"
  end

  it "traces a run as one trace across gateway, workflow, brain, sandbox and MCP" do
    fake_llm.load("observability")
    reply = gateway.start_run("e2e", "e2e-echo", { "text" => "otel-trigger-canary" },
                              dedupe_key: "otel-#{SecureRandom.hex(4)}")
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")

    admit = fake_otlp.wait_for("the run's admission span") do |spans|
      spans.find { |s| s["name"] == "fleet.run.admit" && s["attributes"]["fleet.run_id"] == run_id }
    end
    # The sandbox exports when it exits at the end of the run; the scripts server's span is last.
    trace = fake_otlp.wait_for("a connected trace with the sandbox's spans", trace_id: admit["trace_id"]) do |spans|
      spans if spans.any? { |s| scripts_request?(s) } && connected?(spans)
    end
    by_name = trace.group_by { |s| s["name"] }
    by_id = trace.index_by { |s| s["span_id"] }
    parent = ->(span) { by_id.fetch(span["parent_span_id"]) }

    expect(trace.pluck("service").uniq)
      .to contain_exactly("fleet-gateway", "fleet-brain", "fleet-control", "fleet-sandbox")
    expect(admit).to include("service" => "fleet-gateway", "kind" => "server", "parent_span_id" => "")
    expect(admit["links"].size).to eq(1) # the API request that admitted it, in its own trace
    expect(parent.call(by_name.fetch("RunWorkflow:AgentRunWorkflow").first)["name"])
      .to eq("StartWorkflow:AgentRunWorkflow")

    turns = by_name.fetch("fleet.turn").sort_by { |s| s["start_ns"] }
    expect(turns.map { |t| t["attributes"]["fleet.turn"] }).to eq([1, 2])
    expect(turns.pluck("service").uniq).to eq(["fleet-brain"])

    chats = by_name.fetch("chat anthropic/claude-sonnet-4-5").sort_by { |s| s["start_ns"] }
    expect(chats.map { |c| parent.call(parent.call(parent.call(c)))["span_id"] }).to eq(turns.pluck("span_id"))
    expect(chats.first["attributes"]).to include(
      "gen_ai.operation.name" => "chat", "gen_ai.provider.name" => "anthropic",
      "gen_ai.request.model" => "anthropic/claude-sonnet-4-5",
      "gen_ai.response.model" => start_with("claude-sonnet-4-5"),
      "gen_ai.usage.input_tokens" => 1201, "gen_ai.usage.output_tokens" => 41,
      "gen_ai.usage.cache_creation.input_tokens" => 3001, "gen_ai.usage.cache_read.input_tokens" => 0,
      "gen_ai.response.finish_reasons" => ["tool_use"], "fleet.run_id" => run_id, "fleet.turn" => 1
    )
    ledger = costs(run_id).select { |c| c["provider"] == "anthropic" }.pluck("cost_usd_micros")
    expect(chats.map { |c| c["attributes"]["fleet.cost.usd_micros"] }).to eq(ledger)
    expect(ledger.first).to be_positive

    start_sandbox = by_name.fetch("RunActivity:sandbox.start").first
    expect(start_sandbox).to include("service" => "fleet-control")
    expect(start_sandbox["attributes"]).to include("fleet.run_id" => run_id)

    tool = by_name.fetch("execute_tool scripts__echo").first
    expect(tool["service"]).to eq("fleet-sandbox")
    expect(tool["attributes"]).to include("gen_ai.tool.name" => "scripts__echo", "fleet.tool.status" => "ok",
                                          "fleet.tool.source" => "scripts")
    expect(parent.call(tool)["name"]).to eq("RunActivity:tool.invoke")
    expect(parent.call(parent.call(parent.call(tool)))["span_id"]).to eq(turns.first["span_id"])
    mcp = by_name.fetch("tools/call echo").first
    expect(parent.call(mcp)["span_id"]).to eq(tool["span_id"])
    served = trace.select { |s| scripts_request?(s) }
    expect(served.pluck("parent_span_id").uniq).to eq([mcp["span_id"]])

    values = fake_otlp.spans.flat_map { |s| s["attributes"].values.flatten.map(&:to_s) + [s["name"]] }
    expect(values.grep(Regexp.union(secrets))).to eq([])
    expect(values.grep(Regexp.union(transcript_canaries))).to eq([])
  end
end

# typed: false
# frozen_string_literal: true

require "open3"
require "rbconfig"

# `fleet test` against the compose stack: the example agent's cases run as a real CLI
# process whose brain activities write to the e2e Postgres and call the e2e fake LLM, on
# the e2e Temporal in a namespace of their own so the stack's workers never take its tasks.
RSpec.describe "fleet test end to end", :e2e do
  let(:example_dir) { File.join(E2E::ROOT, "examples", "k8s-alert-triage") }
  let(:namespace) { "fleet-test-#{SecureRandom.hex(4)}" }

  # The command reads the stack's environment like the workers do (boot file, database).
  # FLEET_MODEL_CONFIG is dropped so the agent keeps the platform aliases and prices;
  # fleet test supplies registry stand-ins for models the offline registry lacks.
  define_method(:fleet_test) do
    env = stack.process_env.except("FLEET_MODEL_CONFIG", "RUBYOPT")
    args = ["bin/fleet", "test", example_dir, "--json", "--temporal", stack.temporal_address,
            "--namespace", namespace, "--database-url", stack.database_url, "--fake-llm", stack.fake_llm_url]
    out, err, status = Open3.capture3(env, RbConfig.ruby, *args, chdir: E2E::ROOT)
    [JSON.parse(out), err, status]
  rescue JSON::ParserError
    raise E2E::Error, "fleet test printed no JSON:\nstdout: #{out}\nstderr: #{err}"
  end

  it "runs the example agent's cases and records them in Postgres" do
    report, err, status = fleet_test
    expect(status.exitstatus).to eq(0), "stderr: #{err}\n#{JSON.pretty_generate(report)}"
    cases = report.fetch("cases").index_by { |c| c.fetch("name") }
    expect(cases.keys).to include("crashloop_oom", "deploy_regression_rollback", "restart_spike_metrics")
    expect(cases.values).to all(include("passed" => true, "failures" => []))

    cluster_tools = { "crashloop_oom" => %w[kubernetes__get kubernetes__events kubernetes__describe],
                      "deploy_regression_rollback" => %w[kubernetes__rollout_status kubernetes__rollout_undo] }
    { "crashloop_oom" => [7, 11], "deploy_regression_rollback" => [6, 9] }.each do |name, (turns, tool_calls)|
      run_id = cases.dig(name, "run_id")
      run = wait_for_run(run_id)
      expect([run.status, run.turns, run.tool_calls]).to eq(["succeeded", turns, tool_calls])
      expect(run.outcome.summary).to include("Write-up: https://www.notion.so/fixture-page-1")

      messages = transcript(run_id)
      expect(messages.first(2).map(&:role)).to eq(%w[system user])
      expect(messages.count { |m| m.role == "assistant" }).to eq(turns)
      expect(messages.select { |m| m.role == "tool" }.map(&:content)).to include(a_string_including("fixture-page-1"))

      ledger = costs(run_id)
      expect(ledger.pluck("turn")).to eq((1..turns).to_a)
      expect(ledger).to all(include("provider" => "anthropic", "model" => "claude-sonnet-5-5",
                                    "cost_usd_micros" => a_kind_of(Integer).and(be_positive)))
      expect(run.spend_usd_micros).to be_an(Integer).and eq(ledger.sum { |c| c.fetch("cost_usd_micros") })
      expect(cases.dig(name, "cost_micros")).to eq(run.spend_usd_micros)

      # Every call the model made is on record with its kind and, for MCP and scripts
      # tools, the server that answered it; none is left started or awaiting approval.
      records = Registry::ToolCall.where(run_id: run_id).map { |row| store.find_tool_call(row.idempotency_key) }
      expect(records.size).to eq(tool_calls)
      expect(records.map(&:status)).to all(satisfy { |st| %w[finished denied].include?(st) })
      expect(records.select { |r| r.status == "denied" }.map { |r| r.decision&.action }).to all(eq("deny"))
      kinds = records.to_h { |r| [r.call.name, [r.source, r.server]] }
      expect(kinds).to include("loki__query" => %w[mcp loki], "shell" => ["shell", nil])
      expect(kinds.slice(*cluster_tools.fetch(name))).to eq(cluster_tools.fetch(name).index_with { %w[mcp kubernetes] })
      expect(kinds.select { |tool, _| tool.start_with?("scripts__") }.values.uniq).to eq([%w[scripts scripts]])
      expect(kinds).to include("finish" => ["builtin", nil]) # finishing returns no result to hash
      expect(records.reject { |r| r.call.name == "finish" }.map(&:result_sha256)).to all(match(/\A\h{64}\z/))
    end

    oom = Registry::ToolCall.where(run_id: cases.dig("crashloop_oom", "run_id"))
                            .map { |row| store.find_tool_call(row.idempotency_key) }
    writeup = oom.find { |r| r.call.name == "notion__create_writeup" }
    expect(writeup.to_h).to include("source" => "mcp", "server" => "notion", "status" => "finished",
                                    "result_status" => "ok")
    expect(writeup.decision.to_h).to include("action" => "allow", "source" => "yaml")
    expect(audit_events(cases.dig("crashloop_oom", "run_id")).select { |e| e.kind == "tool_call" }.size)
      .to eq(oom.size)

    # The model never names the namespace; the kubernetes calls reach the tool with the one
    # the agent pins (the report's calls carry the arguments as invoked).
    get = oom.find { |r| r.call.name == "kubernetes__get" }
    expect(get.to_h).to include("status" => "finished", "result_status" => "ok")
    expect(get.call.arguments).to eq("kind" => "pods", "label_selector" => "app=checkout")
    invoked = cases.values.flat_map { |c| c.fetch("calls") }.select { |c| c["tool"].start_with?("kubernetes__") }
    expect(invoked.size).to eq(5)
    expect(invoked.map { |c| c.dig("arguments", "namespace") }).to all(eq("payments"))

    # The shell cannot reach the cluster, so the kubectl delete is denied; the rollback goes
    # through kubernetes__rollout_undo, which ran only once @payments-oncall approved it.
    rollback = cases.dig("deploy_regression_rollback", "run_id")
    records = Registry::ToolCall.where(run_id: rollback).map { |row| store.find_tool_call(row.idempotency_key) }
    denied = records.select { |r| r.status == "denied" }
    expect(denied.map { |r| r.call.arguments["command"] }).to eq(["kubectl delete pod -n payments -l app=checkout"])
    decided = audit_events(rollback).select { |e| e.kind == "approval_decided" }
    expect(decided.map { |e| [e.actor, e.detail["approved"]] }).to eq([["@payments-oncall", true]])
    expect(decided.first.detail.dig("call", "name")).to eq("kubernetes__rollout_undo")
    approved = store.find_tool_call(decided.first.detail.fetch("request_id"))
    expect(approved.to_h).to include("source" => "mcp", "server" => "kubernetes", "status" => "finished",
                                     "approval_id" => decided.first.detail.fetch("request_id"))
    expect(approved.call.arguments).to eq("name" => "checkout")

    # The fake keeps the requests of the last case it was loaded with: one per model turn.
    requests = fake_llm.requests
    turns = wait_for_run(cases.values.last.fetch("run_id")).turns
    expect(requests.size).to eq(turns)
    expect(requests.pluck("response_index")).to eq((0...turns).to_a)
    expect(requests.first.dig("body", "model")).to eq("claude-sonnet-5-5")
  end
end

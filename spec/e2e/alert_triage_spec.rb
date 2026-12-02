# typed: false
# frozen_string_literal: true

# Webhook -> gateway -> run row in Postgres -> AgentRunWorkflow on Temporal -> sandbox tool
# call -> fake LLM -> transcript and costs in Postgres, all through the real processes.
RSpec.describe "Alert triage end to end", :e2e do
  before { deploy_agent("e2e-echo") }

  describe "an Alertmanager webhook" do
    let(:fingerprint) { "am-#{SecureRandom.hex(6)}" }

    it "runs the agent through a tool call to a final answer and records transcript and cost" do
      fake_llm.load("echo_then_answer")

      reply = gateway.alertmanager("e2e", "e2e-echo", alertmanager_payload(fingerprint: fingerprint))
      expect(reply.status).to eq(202)
      started = reply.body.fetch("results").first
      run_id = started.fetch("run_id")
      expect(started).to include("started" => true, "workflow_id" => "agent:e2e/e2e-echo:alert:#{fingerprint}")
      expect(run_row(run_id)).not_to be_nil # the gateway writes the run before starting the workflow

      outcome = wait_for_workflow(started.fetch("workflow_id"))
      expect(outcome).to include("status" => "succeeded", "turns" => 2, "tool_calls" => 1)

      run = wait_for_run(run_id)
      expect([run.status, run.turns, run.tool_calls]).to eq(["succeeded", 2, 1])
      expect(run.outcome.summary).to eq("Echo returned E2E ALERT. Nothing else to report.")

      messages = transcript(run_id)
      expect(messages.map(&:role)).to eq(%w[system user assistant tool assistant])
      expect(messages[1].content).to include("Trigger source: alertmanager", fingerprint)
      expect(messages[2].tool_calls.map(&:name)).to eq(["scripts__echo"])
      expect(messages[3].content).to include("E2E ALERT")
      expect(messages[4].content).to eq("Echo returned E2E ALERT. Nothing else to report.")

      ledger = costs(run_id)
      expect(ledger.pluck("turn")).to eq([1, 2])
      # RubyLLM resolves the alias claude-sonnet-4-5 to its dated id from the model registry.
      expect(ledger).to all(include("provider" => "anthropic", "model" => start_with("claude-sonnet-4-5")))
      expect(ledger.first["usage"]).to include("input_tokens" => 1200, "output_tokens" => 40,
                                               "cache_creation_tokens" => 3000, "cached_tokens" => 0)
      expect(ledger.last["usage"]).to include("input_tokens" => 150, "cached_tokens" => 3000)
      expect(ledger).to all(include("cost_usd_micros" => a_kind_of(Integer).and(be_positive)))
      expect(run.spend_usd_micros).to be_an(Integer).and eq(ledger.sum { |c| c.fetch("cost_usd_micros") })

      requests = fake_llm.requests
      expect(requests.size).to eq(2)
      expect(requests.pluck("api")).to eq(%w[anthropic anthropic])
      first = requests.first.fetch("body")
      expect(first["model"]).to start_with("claude-sonnet-4-5")
      expect(first["tools"].pluck("name")).to include("scripts__echo", "finish")
      expect(JSON.generate(first["system"])).to include("cache_control")
      expect(requests.first["headers"]).to include("x-api-key" => "[redacted]")
    end

    it "acknowledges a resolve for a run that already finished without signaling anything" do
      fake_llm.load("echo_then_answer")
      started = gateway.alertmanager("e2e", "e2e-echo", alertmanager_payload(fingerprint: fingerprint))
                       .body.fetch("results").first
      wait_for_workflow(started.fetch("workflow_id"))

      reply = gateway.alertmanager("e2e", "e2e-echo",
                                   alertmanager_payload(fingerprint: fingerprint, status: "resolved"))
      expect(reply.status).to eq(200)
      expect(reply.body.fetch("results").first).to include("signaled" => false)
      resolve = trigger_events(dedupe_key: "alert:#{fingerprint}").reject(&:accepted)
      expect(resolve.map(&:reason)).to eq(["no running workflow for #{started.fetch('workflow_id')}"])
    end
  end

  describe "a Grafana webhook resolved while the run is in flight" do
    let(:fingerprint) { "gf-#{SecureRandom.hex(6)}" }

    it "signals the workflow, which tells the agent its alert resolved" do
      fake_llm.load("resolve_while_running")

      reply = gateway.grafana("e2e", "e2e-echo", grafana_payload(fingerprint: fingerprint))
      expect(reply.status).to eq(202)
      started = reply.body.fetch("results").first
      fake_llm.wait_for_requests(1) # turn 1 is now held at the "first-turn" gate

      resolved = gateway.grafana("e2e", "e2e-echo", grafana_payload(fingerprint: fingerprint, status: "resolved"))
      expect(resolved.status).to eq(200)
      expect(resolved.body.fetch("results").first).to include("signaled" => true,
                                                              "workflow_id" => started.fetch("workflow_id"))
      fake_llm.open_gate("first-turn")

      outcome = wait_for_workflow(started.fetch("workflow_id"))
      expect(outcome).to include("status" => "succeeded",
                                 "summary" => "The alert resolved while I was checking; closing out.")

      run_id = started.fetch("run_id")
      expect(wait_for_run(run_id).status).to eq("succeeded")
      notes = transcript(run_id).select { |m| m.role == "user" }.map(&:content)
      expect(notes.last).to include("The triggering alert has resolved", '"status":"resolved"')
      expect(transcript(run_id).first(2).last.content).to include("Trigger source: grafana")

      expect(fake_llm.requests.pluck("response_index")).to eq([0, 1])
      resolve = trigger_events(dedupe_key: "alert:#{fingerprint}").reject(&:run_id)
      expect(resolve.map(&:reason)).to eq(["signaled trigger_update"])
    end
  end
end

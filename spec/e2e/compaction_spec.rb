# typed: false
# frozen_string_literal: true

# A run whose context outgrows the model's window (design §11.3): the brain summarizes the
# early turns into a new epoch, the workflow continues as new, and the run finishes on the
# compacted transcript. Postgres keeps every epoch, the ledger books the summary call, and
# the requests after compaction reuse the cached system and tools prefix.
RSpec.describe "Transcript compaction end to end", :e2e do
  before { deploy_agent("e2e-compact") }

  it "compacts, continues as new, and keeps the full transcript and the cached prefix" do
    fake_llm.load("compaction")
    reply = gateway.start_run("e2e", "e2e-compact", { "text" => "echo five steps" })
    expect(reply.status).to eq(202)
    workflow_id = reply.body.fetch("workflow_id")
    run_id = reply.body.fetch("run_id")

    outcome = wait_for_workflow(workflow_id)
    expect(outcome).to include("status" => "succeeded", "turns" => 6, "tool_calls" => 5)
    run = wait_for_run(run_id)
    expect([run.status, run.epoch]).to eq(["succeeded", 1])
    expect(run.outcome.summary).to eq("Echoed five steps; nothing else to report.")

    # The workflow that finished is a continuation of the one the gateway started.
    started = temporal.workflow_handle(workflow_id).fetch_history.events.first
    expect(started.workflow_execution_started_event_attributes.continued_execution_run_id).not_to be_empty

    # Epoch 0 is untouched: system, trigger, then five assistant/tool pairs.
    old = store.messages(run_id, epoch: 0)
    expect(old.map(&:role)).to eq(%w[system user] + (%w[assistant tool] * 5))
    expect(old.select { |m| m.role == "tool" }.map(&:content)).to all(include("STEP"))

    # Epoch 1: the identical system row, the summary, the last four turns raw, then turn 6.
    new = store.messages(run_id, epoch: 1)
    expect(new.map(&:role)).to eq(%w[system user] + (%w[assistant tool] * 4) + %w[assistant])
    expect(new[0].content).to eq(old[0].content)
    expect(new[1].content).to start_with("[Context compacted at turn 5: 3 earlier messages were summarized.")
    expect(new[1].content).to include("## Facts learned\n- STEP 1 echoed")
    expect(new[2].tool_calls.map(&:arguments)).to eq([{ "text" => "step 2" }])
    expect(new.last.content).to eq("Echoed five steps; nothing else to report.")

    compacted = audit_events(run_id).find { |e| e.kind == "transcript.compacted" }
    expect(compacted.detail).to include("turn" => 5, "epoch" => 1, "summarized_messages" => 3)
    expect(compacted.detail["model"]).to start_with("claude-haiku-4-5")

    # The summary call is in the ledger under turn -1, beside the six turns' rows.
    ledger = costs(run_id)
    expect(ledger.pluck("turn")).to eq([-1, 1, 2, 3, 4, 5, 6])
    expect(ledger.first).to include("provider" => "anthropic", "model" => start_with("claude-haiku-4-5"))
    expect(ledger.first["usage"]).to include("input_tokens" => 900, "output_tokens" => 60)
    expect(ledger.drop(1)).to all(include("model" => start_with("claude-sonnet-4-5")))
    expect(run.spend_usd_micros).to be_an(Integer).and eq(ledger.sum { |c| c.fetch("cost_usd_micros") })

    # Requests: five turns, the summary, then turn 6 on the new epoch.
    requests = fake_llm.requests.map { |r| r.fetch("body") }
    expect(requests.size).to eq(7)
    summary_request = requests[5]
    expect(summary_request["model"]).to start_with("claude-haiku-4-5")
    expect(JSON.generate(summary_request["messages"])).to include("STEP 1")
    expect(JSON.generate(summary_request["messages"])).not_to include("STEP 2")

    first, after = requests.values_at(0, 6)
    expect(after["model"]).to start_with("claude-sonnet-4-5")
    expect(after["system"]).to eq(first["system"])
    expect(after["tools"]).to eq(first["tools"])
    expect(JSON.generate(after["system"])).to include("cache_control")
    expect(after["tools"].last).to include("cache_control" => { "type" => "ephemeral" })
  end

  # The turn gap (`compact_min_turn_gap`, 10 by default) rate-limits compaction only while
  # the next request still fits; one turn after the first compaction the prompt is over
  # the hard limit again, so the workflow compacts a second time at once.
  it "compacts again inside the turn gap when the next request would not fit" do
    fake_llm.load("compaction_gap")
    reply = gateway.start_run("e2e", "e2e-compact", { "text" => "echo six steps" })
    expect(reply.status).to eq(202)
    workflow_id = reply.body.fetch("workflow_id")
    run_id = reply.body.fetch("run_id")

    outcome = wait_for_workflow(workflow_id)
    expect(outcome).to include("status" => "succeeded", "turns" => 7, "tool_calls" => 6)
    run = wait_for_run(run_id)
    expect([run.status, run.epoch]).to eq(["succeeded", 2])
    expect(run.outcome.summary).to eq("Echoed six steps; nothing else to report.")

    compactions = audit_events(run_id).select { |e| e.kind == "transcript.compacted" }
    expect(compactions.map { |e| e.detail.values_at("turn", "epoch", "summarized_messages") })
      .to eq([[5, 1, 3], [6, 2, 3]])

    # Every epoch is in Postgres: epoch 0 untouched, epoch 1 as it stood at turn 6, epoch 2 final.
    old = store.messages(run_id, epoch: 0)
    expect(old.map(&:role)).to eq(%w[system user] + (%w[assistant tool] * 5))
    mid = store.messages(run_id, epoch: 1)
    expect(mid.map(&:role)).to eq(%w[system user] + (%w[assistant tool] * 5))
    expect(mid[1].content).to start_with("[Context compacted at turn 5: 3 earlier messages were summarized.")
    expect(mid.last.content).to include("STEP 6")
    new = store.messages(run_id, epoch: 2)
    expect(new.map(&:role)).to eq(%w[system user] + (%w[assistant tool] * 4) + %w[assistant])
    expect([mid[0].content, new[0].content]).to eq([old[0].content] * 2)
    expect(new[1].content).to start_with("[Context compacted at turn 6: 3 earlier messages were summarized.")
    expect(new[1].content).to include("- STEP 1 and STEP 2 echoed")
    expect(new[2].tool_calls.map(&:arguments)).to eq([{ "text" => "step 3" }])
    expect(new.last.content).to eq("Echoed six steps; nothing else to report.")

    # Both summary calls are in the ledger, under turns -2 and -1.
    ledger = costs(run_id)
    expect(ledger.pluck("turn")).to eq([-2, -1, 1, 2, 3, 4, 5, 6, 7])
    expect(ledger.first(2)).to all(include("model" => start_with("claude-haiku-4-5")))
    expect(run.spend_usd_micros).to be_an(Integer).and eq(ledger.sum { |c| c.fetch("cost_usd_micros") })

    # Requests: five turns, summary 1, turn 6, summary 2, turn 7; the cached prefix holds.
    requests = fake_llm.requests.map { |r| r.fetch("body") }
    expect(requests.map { |r| r["model"][/haiku|sonnet/] })
      .to eq(%w[sonnet sonnet sonnet sonnet sonnet haiku sonnet haiku sonnet])
    first, last = requests.values_at(0, 8)
    expect(last["system"]).to eq(first["system"])
    expect(last["tools"]).to eq(first["tools"])
  end
end

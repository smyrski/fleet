# typed: false
# frozen_string_literal: true

# Subagents end to end (design §12): a parent run fans out to two child AgentRunWorkflows
# through the real gateway, brain, control and sandbox workers. Each child is checked by
# the parent's OpenAPPA hook, prepared by the brain (its run row and lineage in Postgres),
# runs in its own sandbox with the intersection of the two agents' tools, and takes its
# approvals from the parent's approvers. The parent reads only the children's `finish`
# payloads, and its spend, its run row and its quota entry include theirs, in integer
# micros. Cancelling the parent cancels the tree.
RSpec.describe "Subagents end to end", :e2e do
  before do
    deploy_agent("e2e-sub-child")
    deploy_agent("e2e-sub-parent")
  end

  define_method(:children) { |run_id| store.child_runs(run_id) }

  define_method(:approve) do |run_id|
    request = store.approvals_for_run(run_id).first.request
    reply = gateway.signal(run_id, "approval", { "request_id" => request.id, "approved" => true,
                                                 "approver" => "e2e-oncall" })
    expect(reply.status).to eq(202)
    request
  end

  define_method(:requests_for) do |marker|
    fake_llm.requests.map { |r| r.fetch("body") }.select { |b| JSON.generate(b["messages"]).include?(marker) }
  end

  it "spawns two children, takes a child's approval, returns their answers and rolls their spend up" do
    fake_llm.load("subagents")
    reply = gateway.start_run("e2e", "e2e-sub-parent", { "text" => "PARENT-FANOUT" })
    expect(reply.status).to eq(202)
    run_id = reply.body.fetch("run_id")
    alpha, beta = E2E.wait_until(timeout_ms: E2E::Helpers::RUN_TIMEOUT_MS, message: "BETA waiting for its approval") do
      kids = children(run_id)
      kids if kids.size == 2 && kids.last.status == "waiting_approval"
    end
    expect([alpha.run_id, beta.run_id]).to eq(["#{run_id}_s1", "#{run_id}_s2"])

    # The child's approval request is the parent's approvers' to decide, in the child run.
    request = approve(beta.run_id)
    expect(request.approvers).to eq(["@fleet-platform"])
    outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
    expect(outcome).to include("status" => "succeeded", "summary" => "Leak found by ALPHA; fix echoed by BETA.")

    # Lineage on the child rows and columns; the spawn binding names the parent's checked call.
    parent = wait_for_run(run_id)
    kids = children(run_id).map { |k| wait_for_run(k.run_id) }
    expect(kids.map(&:status)).to eq(%w[succeeded succeeded])
    kids.each do |kid|
      expect(kid.lineage.to_h).to include("root_run_id" => run_id, "parent_run_id" => run_id, "depth" => 1)
      expect(kid.lineage.spawn_binding).to start_with("#{run_id}:1:")
      expect(kid.workflow_id).to eq("subagent:#{kid.run_id}")
      expect(Registry::Run.find(kid.run_id).attributes).to include("parent_run_id" => run_id, "depth" => 1)
    end
    expect(audit_events(run_id).count { |e| e.kind == "subagent_spawned" }).to eq(2)

    # BETA ran its approved echo with the intersection of tools: no post_message (the parent
    # lacks it), no ask_human, and the budget the parent carved (the smaller of 40% of what
    # was left and the $0.25 asked for).
    beta_tools = requests_for("Task: TASK-BETA").first.fetch("tools").pluck("name")
    expect(beta_tools).to include("shell", "finish")
    expect(beta_tools).not_to include("post_message", "ask_human", "spawn_subagent")
    spawned = audit_events(run_id).select { |e| e.kind == "subagent_spawned" }.to_h do |e|
      [e.detail["child_run_id"], e.detail["max_usd_micros"]]
    end
    expect(spawned.fetch(beta.run_id)).to eq(250_000)
    expect(store.approvals_for_run(beta.run_id).first.decision.to_h).to include("approved" => true,
                                                                                "approver" => "e2e-oncall")
    expect(transcript(beta.run_id).map(&:content).join).to include("beta-fixed")

    # The parent model read the children's finish payloads, never their transcripts.
    answers = JSON.parse(transcript(run_id).select { |m| m.role == "tool" }.last.content)
    expect(answers.map { |a| [a["run_id"], a["status"], a["summary"]] })
      .to eq([[alpha.run_id, "succeeded", "ALPHA found the leak in the cache"],
              [beta.run_id, "succeeded", "BETA echoed the fix"]])

    # Spend rolls up in integer micros: the parent's row, the subtree ledger, and the root's
    # settled quota entry agree; the children hold no reservation of their own.
    ledger = [run_id, alpha.run_id, beta.run_id].sum { |id| costs(id).sum { |c| c.fetch("cost_usd_micros") } }
    expect(costs(beta.run_id)).to all(include("root_run_id" => run_id))
    expect(answers.sum { |a| a["spend_usd_micros"] }).to eq(ledger - costs(run_id).sum { |c| c["cost_usd_micros"] })
    expect([parent.spend_usd_micros, store.spend_for_run(run_id)]).to eq([ledger, ledger])
    entry = Registry::QuotaEntry.find_by(run_id: run_id)
    expect(entry.attributes).to include("settled" => true, "amount_usd_micros" => ledger)
    expect(Registry::QuotaEntry.where(run_id: [alpha.run_id, beta.run_id])).to be_empty
  end

  it "cancels the children when the parent is cancelled" do
    fake_llm.load("subagents_cancel")
    reply = gateway.start_run("e2e", "e2e-sub-parent", { "text" => "PARENT-CANCEL" })
    run_id = reply.body.fetch("run_id")
    E2E.wait_until(timeout_ms: E2E::Helpers::RUN_TIMEOUT_MS, message: "both children waiting for approvals") do
      kids = children(run_id)
      kids.size == 2 && kids.all? { |k| k.status == "waiting_approval" }
    end

    expect(gateway.signal(run_id, "cancel").status).to eq(202)
    outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
    expect(outcome).to include("status" => "canceled", "summary" => "Canceled; both subagents stopped.")
    kids = children(run_id).map { |k| wait_for_run(k.run_id) }
    expect(kids.map { |k| [k.status, k.outcome.summary] })
      .to eq([["canceled", "GAMMA stopped before its echo."], ["canceled", "DELTA stopped before its echo."]])
    # Each child's sandbox is stopped and nothing ran its echo.
    kids.each do |kid|
      expect(audit_events(kid.run_id).map(&:kind)).to include("sandbox.stopped")
      expect(transcript(kid.run_id).map(&:content).join).to include("cancel requested while waiting for approval")
    end
    answers = JSON.parse(transcript(run_id).select { |m| m.role == "tool" }.last.content)
    expect(answers.pluck("status")).to eq(%w[canceled canceled])
    expect(wait_for_run(run_id).spend_usd_micros).to eq(store.spend_for_run(run_id))
  end
end

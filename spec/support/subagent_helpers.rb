# typed: false
# frozen_string_literal: true

require "fleet/workflows"
require_relative "factories"
require_relative "loop_helpers"

# Builders and drivers for subagent specs: the loop-level ones expect `loop` and
# `subagents`, the Temporal ones `client` and `script` (WorkflowFakes::Script).
module SubagentHelpers
  C = Fleet::Contracts
  P = Fleet::Workflows::Payloads

  def allow_out
    C::ToolInvokeOutput.new(status: "ok", decision: C::PolicyDecision.new(action: "allow", source: "appa"))
  end

  def deny_out(content)
    C::ToolInvokeOutput.new(status: "denied", content: content,
                            decision: C::PolicyDecision.new(action: "deny", source: "appa"))
  end

  def ok_out(content) = C::ToolInvokeOutput.new(status: "ok", content: content)

  # What subagent.prepare answers for a child of run_1.
  def prepared(run_id = "run_1_s1", usd: 2_000_000)
    plan = Factories.run_plan(agent: Factories.agent_ref(name: "log-digger"),
                              budget: Factories.budget(max_usd_micros: usd))
    child = Factories.run_input(run_id: run_id, plan: plan,
                                lineage: Factories.lineage(parent_run_id: "run_1", depth: 1, spawn_binding: "b"))
    P::SubagentPrepareOutput.new(run_input: child, workflow_id: "subagent:#{run_id}")
  end

  def collected(status: "succeeded", summary: "found it", spend: 400_000, trust: nil, tainted_by: [])
    P::SubagentCollectOutput.new(status: status, summary: summary, actions_taken: ["looked"],
                                 spend_usd_micros: spend, trust: trust, tainted_by: tainted_by)
  end

  # Spawns one child through its OpenAPPA check; returns the SpawnSubagent command.
  def spawn_through_check(id, args = {})
    turn(loop, [tc(id, "spawn_subagent", { "agent" => "log-digger", "task" => "dig" }.merge(args))])
    loop.next_step
    subagents.checked(allow_out)
    loop.next_step
  end

  # Runs one turn of the given calls and returns what the model reads of each.
  def errors_for(*calls)
    turn(loop, calls)
    flush(loop).map(&:content)
  end

  def spawn_call(id, wait: true)
    tc(id, "spawn_subagent", { "agent" => "log-digger", "task" => "dig #{id}", "wait" => wait })
  end

  def child(run_id) = client.workflow_handle("subagent:#{run_id}:#{script.token}")

  def waiting_approval?(run_id)
    child(run_id).query("status")["waiting_reason"] == "waiting_approval"
  rescue Temporalio::Error::RPCError, Temporalio::Error::WorkflowQueryFailedError
    false
  end

  # What a run's model read back, in order (transcript.append entries).
  def results_of(run_id)
    script.calls("transcript.append").select { |c| c["run_id"] == run_id }.flat_map { |c| c["entries"] }
          .map { |e| e["content"] }
  end
end

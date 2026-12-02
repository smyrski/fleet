# typed: false
# frozen_string_literal: true

require "fleet"

# Minimal builders for contracts used across specs.
module Factories
  module_function

  def agent_ref(team: "payments", name: "k8s-alert-triage")
    Fleet::Contracts::AgentRef.new(team: team, name: name)
  end

  def budget(**overrides)
    defaults = { max_usd_micros: 5_000_000, max_turns: 20, max_tool_calls: 50, max_wallclock_seconds: 3600 }
    Fleet::Contracts::Budget.new(**defaults, **overrides)
  end

  def tool_schema(name: "loki__query", **overrides)
    defaults = { name: name, description: "Query logs", input_schema: { "type" => "object", "properties" => {} } }
    Fleet::Contracts::ToolSchema.new(**defaults, **overrides)
  end

  def model_spec(**overrides)
    Fleet::Contracts::ModelSpec.new(primary: "anthropic/claude-sonnet-5-5", **overrides)
  end

  def sandbox_spec(**overrides)
    Fleet::Contracts::SandboxSpec.new(**overrides)
  end

  def run_plan(**overrides)
    defaults = {
      agent: agent_ref, bundle_hash: "sha256:abc", system_prompt: "You are a triage assistant.",
      model: model_spec, tools: [tool_schema], sandbox: sandbox_spec, budget: budget
    }
    Fleet::Contracts::RunPlan.new(**defaults, **overrides)
  end

  def caller(type: "user", id: "u1")
    Fleet::Contracts::Caller.new(type: type, id: id)
  end

  def trigger_event(**overrides)
    defaults = {
      id: "evt_1", source: "api", received_at: "2026-10-31T00:00:00Z", agent: agent_ref,
      dedupe_key: "api:evt_1", caller: caller, payload: { "text" => "hello" }
    }
    Fleet::Contracts::TriggerEvent.new(**defaults, **overrides)
  end

  def lineage(root_run_id: "run_1", **overrides)
    Fleet::Contracts::Lineage.new(root_run_id: root_run_id, **overrides)
  end

  def run_input(**overrides)
    defaults = {
      run_id: "run_1", plan: run_plan, trigger: trigger_event, lineage: lineage,
      bundle_uri: "file:///tmp/bundle.tar"
    }
    Fleet::Contracts::RunInput.new(**defaults, **overrides)
  end

  def run_record(**overrides)
    defaults = {
      run_id: "run_1", agent: agent_ref, bundle_hash: "sha256:abc", trigger_id: "evt_1",
      lineage: lineage, status: "running", started_at: "2026-10-31T00:00:00Z"
    }
    Fleet::Registry::RunRecord.new(**defaults, **overrides)
  end

  # An unused approval token of `run_id` (its value is not kept).
  def approval_token_record(run_id)
    _token, digest = Fleet::Registry::ApprovalTokens.mint
    Fleet::Registry::ApprovalTokenRecord.new(digest: digest, approval_id: "#{run_id}:1:c", run_id: run_id, call_id: "c",
                                             tool: "t", args_digest: "d", issued_at: "x", expires_at: "z")
  end
end

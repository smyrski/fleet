# typed: false
# frozen_string_literal: true

require "fleet/workflows"
require_relative "factories"

# Builders and drivers for AgentLoop scenario specs.
module LoopHelpers
  C = Fleet::Contracts
  Cmd = Fleet::Workflows::Commands

  BUILTIN_NAMES = %w[finish ask_human post_message load_skill read_more remember recall report_findings
                     spawn_subagent await_subagents weird].freeze

  module_function

  def loop_tools
    [
      Factories.tool_schema(name: "loki__query", pinned_arguments: { "tenant" => "payments" }),
      Factories.tool_schema(name: "k8s__restart", risk: "write", idempotent: false),
      Factories.tool_schema(name: "k8s__delete", risk: "destructive"),
      Factories.tool_schema(name: "shell", source: "shell"),
      *BUILTIN_NAMES.map { |n| Factories.tool_schema(name: n, source: "builtin") }
    ]
  end

  def loop_skills
    [C::SkillRef.new(name: "runbook", description: "d", path: "skills/runbook.md")]
  end

  def loop_plan(budget: {}, **overrides)
    Factories.run_plan(tools: loop_tools, skills: loop_skills, budget: Factories.budget(**budget),
                       cli_policy: C::CliPolicy.new(allow: ["^ls "]), **overrides)
  end

  def tc(id, name, args = {})
    C::ToolCall.new(id: id, name: name, arguments: args)
  end

  def llm_out(calls, text: "", cost: 10_000)
    C::LlmCompleteOutput.new(message_id: "m", text: text, tool_calls: calls, usage: C::Usage.new,
                             model_used: "m", provider: "p", cost_usd_micros: cost)
  end

  def tool_out(status: "ok", content: "result", content_ref: nil)
    C::ToolInvokeOutput.new(status: status, content: content, content_ref: content_ref)
  end

  # Boots the loop past sandbox start and transcript init.
  def boot(loop)
    raise "expected StartSandbox" unless loop.next_step.is_a?(Cmd::StartSandbox)

    loop.sandbox_started(C::SandboxStartOutput.new(sandbox_id: "sb", task_queue: "sandbox-run_1", mode: "local"))
    raise "expected InitTranscript" unless loop.next_step.is_a?(Cmd::InitTranscript)

    loop.transcript_initialized
  end

  # Runs one model turn that produces the given tool calls; returns the CallLlm command.
  def turn(loop, calls, text: "", cost: 10_000)
    cmd = loop.next_step
    raise "expected CallLlm, got #{cmd.class}" unless cmd.is_a?(Cmd::CallLlm)

    loop.llm_completed(llm_out(calls, text: text, cost: cost))
    cmd
  end

  # Flushes buffered transcript rows, and ends the turn for OpenAPPA when the sandbox ran a
  # call in it (tool.turn_end); returns the entries.
  def flush(loop)
    cmd = loop.next_step
    raise "expected AppendTranscript, got #{cmd.class}" unless cmd.is_a?(Cmd::AppendTranscript)

    loop.appended
    end_turn(loop) if loop.state.phase == Fleet::Workflows::Phase::TURN_END
    cmd.input.entries
  end

  # Runs the EndTurn command; returns it.
  def end_turn(loop)
    cmd = loop.next_step
    raise "expected EndTurn, got #{cmd.class}" unless cmd.is_a?(Cmd::EndTurn)

    loop.turn_ended
    cmd
  end

  def finish_run(loop)
    cmd = loop.next_step
    raise "expected Finish, got #{cmd.class}" unless cmd.is_a?(Cmd::Finish)

    loop.finished
    cmd
  end
end

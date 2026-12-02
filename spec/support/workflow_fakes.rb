# typed: false
# frozen_string_literal: true

require "securerandom"
require "temporalio/activity"
require "temporalio/error"
require "fleet/workflows"

# Fake implementations of every activity the AgentRunWorkflow calls, scripted per example.
module WorkflowFakes
  # Scripted responses and recorded calls, shared with the worker threads.
  module Script
    MUTEX = Mutex.new

    class << self
      attr_accessor :llm, :tools, :sandbox_start, :skill_error, :notify_fail, :stop_fail, :memory, :compact,
                    :record_fail, :turn_end_fail, :llm_by_run, :child_plan, :collect, :fail_once, :token, :hold

      def reset!
        @llm = []
        # Subagents: model scripts per run id (a child's own), the plan subagent.prepare
        # gives children, subagent.collect answers by child run id, activity names whose
        # first call fails, a token that keeps child workflow ids unique per example, and
        # whether a model call scripted :hold blocks until it is released.
        @llm_by_run = {}
        @child_plan = nil
        @collect = {}
        @fail_once = []
        @token = SecureRandom.hex(4)
        @hold = true
        @tools = []
        @compact = nil
        @sandbox_start = nil
        @skill_error = false
        @notify_fail = false
        @stop_fail = false
        @turn_end_fail = false
        @record_fail = 0 # how many registry.record_tool_calls attempts fail before one succeeds
        @memory = {}
        @calls = Hash.new { |h, k| h[k] = [] }
      end

      def record(name, payload)
        MUTEX.synchronize { @calls[name] << payload }
      end

      def calls(name)
        MUTEX.synchronize { @calls[name].dup }
      end

      def shift(list)
        MUTEX.synchronize { list.shift }
      end

      def llm_for(run_id)
        MUTEX.synchronize { @llm_by_run.fetch(run_id, @llm) }
      end

      # True the first time `name` is called while listed in fail_once.
      def fail_now?(name)
        MUTEX.synchronize { !@fail_once.delete(name).nil? }
      end
    end
  end

  def self.fail!(message)
    raise Temporalio::Error::ApplicationError.new(message, non_retryable: true)
  end

  def self.fake(name, &blk)
    Class.new(Temporalio::Activity::Definition) do
      activity_name name
      define_method(:execute) do |payload|
        info = Temporalio::Activity::Context.current.info
        extra = { "_queue" => info.task_queue, "_max_attempts" => info.retry_policy&.max_attempts }
        Script.record(name, payload.merge(extra))
        blk ? blk.call(payload) : {}
      end
    end
  end

  BRAIN = [
    fake("llm.complete") do |payload|
      out = Script.shift(Script.llm_for(payload["run_id"])) || WorkflowFakes.fail!("no scripted model response")
      out = WorkflowFakes.held if out == :hold
      if out == :too_long
        raise Temporalio::Error::ApplicationError.new(
          "prompt is too long", type: Fleet::Workflows::ActivityCatalog::CONTEXT_LENGTH_ERROR, non_retryable: true
        )
      end
      out == :fail ? WorkflowFakes.fail!("model unavailable") : out
    end,
    fake("transcript.compact") do |p|
      out = Script.compact
      WorkflowFakes.fail!("summarizer down") if out == :fail
      out || { "epoch" => p["epoch"] + 1, "tokens_before" => 1_000, "tokens_after" => 100 }
    end,
    fake("transcript.init"), fake("transcript.append"), fake("registry.update_run"),
    fake("registry.record_audit"), fake("cost.record"),
    fake("registry.record_tool_calls") do |_p|
      failing = Script::MUTEX.synchronize { (Script.record_fail -= 1) >= 0 }
      failing ? WorkflowFakes.fail!("registry down") : {}
    end,
    fake("transcript.load_skill") do |_p|
      Script.skill_error ? WorkflowFakes.fail!("skill missing") : { "content" => "skill body" }
    end,
    fake("memory.set") do |p|
      Script.memory[p["key"]] = p["value"]
      { "content" => "stored #{p['key']}" }
    end,
    fake("memory.get") { |p| { "content" => Script.memory[p["key"]].to_s, "found" => Script.memory.key?(p["key"]) } },
    fake("findings.record") do |p|
      { "version" => p["turn"], "content" => "Findings recorded (version #{p['turn']}). Call report_findings again " \
                                             "as you learn more." }
    end,
    # A child run of the scripted plan, as the brain's subagent.prepare builds it.
    fake("subagent.prepare") do |p|
      if Script.fail_now?("subagent.prepare")
        WorkflowFakes.fail!("subagent payments/log-digger has no deployed version")
      end
      parent = p["parent"]
      budget = Script.child_plan["budget"].merge("max_usd_micros" => p["max_usd_micros"])
      plan = Script.child_plan.merge("budget" => budget)
      lineage = { "root_run_id" => parent["lineage"]["root_run_id"], "parent_run_id" => parent["run_id"],
                  "depth" => parent["lineage"]["depth"] + 1, "spawn_binding" => p["spawn_binding"] }
      { "run_input" => parent.merge("run_id" => p["child_run_id"], "plan" => plan, "task" => p["task"],
                                    "lineage" => lineage, "quiet" => true),
        "workflow_id" => "subagent:#{p['child_run_id']}:#{Script.token}" }
    end,
    fake("subagent.collect") do |p|
      WorkflowFakes.fail!("registry down") if Script.fail_now?("subagent.collect")
      Script.collect.fetch(p["run_id"]) do
        { "status" => "succeeded", "summary" => "child done", "spend_usd_micros" => 100_000 }
      end
    end
  ].freeze

  # A model call that blocks until the spec clears Script.hold (bounded), then answers text.
  def self.held
    deadline = Time.now + 20
    sleep 0.05 while Script.hold && Time.now < deadline
    { "message_id" => "held", "text" => "held", "usage" => {}, "model_used" => "m", "provider" => "p",
      "cost_usd_micros" => 0 }
  end

  SANDBOX = [
    fake("tool.invoke") do |_p|
      out = Script.shift(Script.tools) || WorkflowFakes.fail!("no scripted tool response")
      out == :fail ? WorkflowFakes.fail!("tool crashed") : out
    end,
    fake("tool.read_more") { |_p| { "content" => "more" } },
    fake("tool.turn_end") { |p| Script.turn_end_fail ? WorkflowFakes.fail!("runtime gone") : p },
    fake("tool.builtin_call") do |_p|
      WorkflowFakes.fail!("runtime gone") if Script.fail_now?("tool.builtin_call")
      { "status" => "ok", "decision" => { "action" => "allow", "source" => "appa" } }
    end,
    fake("tool.builtin_result") do |p|
      WorkflowFakes.fail!("runtime gone") if Script.fail_now?("tool.builtin_result")
      { "status" => "ok", "content" => p["content"] }
    end
  ].freeze

  CONTROL = [
    fake("sandbox.start") do |p|
      scripted = Script.sandbox_start
      default = { "sandbox_id" => "sb-1", "task_queue" => p["task_queue"], "mode" => "local" }
      scripted == :fail ? WorkflowFakes.fail!("no capacity") : scripted || default
    end,
    fake("sandbox.stop") { |_p| Script.stop_fail ? WorkflowFakes.fail!("pod gone") : {} },
    fake("approval.request"),
    # A granted approval of a named call comes back with its single-use token.
    fake("approval.record_decision") { |p| p["approved_call"] ? { "approval_token" => "tok-#{p['request_id']}" } : {} },
    fake("notify.message") { |p| Script.notify_fail && p["kind"] == "final" ? WorkflowFakes.fail!("slack down") : {} }
  ].freeze
end

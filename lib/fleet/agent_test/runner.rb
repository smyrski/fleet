# typed: strict
# frozen_string_literal: true

require "securerandom"
require "time"
require "temporalio/client"
require "temporalio/error"
require "temporalio/worker"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/mcp/notion"
require "fleet/workflows/activity_catalog"
require "fleet/workflows/agent_run_workflow"
require "fleet/workflows/state"
require "fleet/agent_test/activities"
require "fleet/agent_test/case"
require "fleet/agent_test/expectations"
require "fleet/agent_test/fake_model"
require "fleet/brain/model_router"
require "fleet/brain/pricing"
require "fleet/agent_test/script"

module Fleet
  module AgentTest
    # Runs one case through the real AgentRunWorkflow on a Temporal server (design §15):
    # the agent loop, policy checks, approvals, budgets and every brain activity, model
    # call included, are the production code. The model is the fake LLM playing the case's
    # script (FakeModel), or with no FakeModel a live model the router reaches (`fleet eval
    # --mode live`); the sandbox and the control side are the case's fixtures. Each
    # case gets its own run id and workers; the registry store is in memory per case or a
    # shared Postgres one, as `store` supplies.
    class Runner
      extend T::Sig

      Catalog = Workflows::ActivityCatalog
      Phase = Workflows::Phase

      # The workflow handle; the time-skipping test environment wraps it in a delegator.
      Handle = T.type_alias { T.untyped }

      DEFAULT_TIMEOUT_MS = 60_000
      POLL_MS = 50
      TEMPLATES_DIR = T.let(File.expand_path("../../../templates/notion", __dir__), String)

      class Result < T::Struct
        const :test_case, Case
        const :run_id, String
        const :outcome, T.nilable(Contracts::RunOutcome)
        const :calls, T::Array[Expectations::Call]
        const :writeups, T::Array[Script::Writeup]
        const :spent_micros, Integer
        const :failures, T::Array[String]
        const :unreplayed, Integer, default: 0

        extend T::Sig

        sig { returns(T::Boolean) }
        def passed?
          failures.empty?
        end
      end

      StoreFactory = T.type_alias { T.proc.returns(Registry::Store) }

      sig do
        params(client: Temporalio::Client, plan: Contracts::RunPlan, agent_dir: String, model: T.nilable(FakeModel),
               router: Brain::ModelRouter, store: StoreFactory, templates: T::Hash[String, MCP::Notion::Template],
               timeout_ms: Integer).void
      end
      def initialize(client:, plan:, agent_dir:, model:, router:, store: -> { Registry::MemoryStore.new }, # rubocop:disable Metrics/ParameterLists
                     templates: MCP::Notion::Template.load_dir(TEMPLATES_DIR), timeout_ms: DEFAULT_TIMEOUT_MS)
        @client = client
        @plan = plan
        @agent_dir = T.let(File.expand_path(agent_dir), String)
        @model = model
        @router = router
        @store = store
        @templates = templates
        @timeout_ms = timeout_ms
      end

      sig { params(test_case: Case).returns(Result) }
      def run(test_case)
        input = run_input(test_case)
        store = @store.call
        create_run_record(store, input)
        @model&.load(test_case.model)
        script = Script.new(test_case, run_id: input.run_id, templates: @templates, strict: !@model.nil?)
        outcome = T.let(
          T.unsafe(Temporalio::Worker).run_all(*workers(input.run_id, store, script)) { execute(input, script) },
          T.nilable(Contracts::RunOutcome)
        )
        result(test_case, input.run_id, store, script, outcome)
      end

      # The run input a trigger for this case would produce, with the case's budget overrides.
      sig { params(test_case: Case).returns(Contracts::RunInput) }
      def run_input(test_case)
        run_id = "test_#{SecureRandom.hex(6)}"
        overrides = { "max_turns" => test_case.max_turns, "max_tool_calls" => test_case.max_tool_calls }.compact
        budget = Contracts::Budget.from_hash(@plan.budget.to_h.merge(overrides))
        plan = Contracts::RunPlan.from_hash(@plan.to_h.merge("budget" => budget.to_h))
        trigger = Contracts::TriggerEvent.new(
          id: "evt_#{run_id}", source: test_case.source, received_at: Time.now.utc.iso8601, agent: plan.agent,
          dedupe_key: "test:#{run_id}", caller: Contracts::Caller.new(type: "user", id: "fleet-test"),
          payload: test_case.payload, labels: test_case.labels
        )
        Contracts::RunInput.new(run_id: run_id, plan: plan, trigger: trigger,
                                lineage: Contracts::Lineage.new(root_run_id: run_id),
                                bundle_uri: "file://#{@agent_dir}")
      end

      private

      sig do
        params(test_case: Case, run_id: String, store: Registry::Store, script: Script,
               outcome: T.nilable(Contracts::RunOutcome)).returns(Result)
      end
      def result(test_case, run_id, store, script, outcome)
        calls = Expectations.calls(store.messages(run_id), script.invoked)
        spent = store.spend_for_run(run_id) # integer micro-USD, summed from the cost rows
        checked = outcome ? Expectations.check(test_case.expect, outcome, calls, spent) : []
        Result.new(test_case: test_case, run_id: run_id, outcome: outcome, calls: calls, writeups: script.writeups,
                   spent_micros: spent, failures: script.problems + unmatched + checked, unreplayed: script.unreplayed)
      end

      # A model call the script had no answer for is an authoring error even when the case
      # asserts nothing about it: the fake answered 400 and the run failed on it. A live
      # model (no script loaded) has no such calls.
      sig { returns(T::Array[String]) }
      def unmatched
        model = @model
        return [] if model.nil?

        model.requests.select { |r| r["response_index"].nil? }
             .map { |r| "model call ##{r['seq']} matched no scripted response" }
      end

      sig do
        params(run_id: String, store: Registry::Store, script: Script).returns(T::Array[Temporalio::Worker])
      end
      def workers(run_id, store, script)
        activities = Activities.for_case(registry: store, router: @router, script: script)
        [
          Temporalio::Worker.new(client: @client, task_queue: Catalog::BRAIN_QUEUE,
                                 workflows: [Workflows::AgentRunWorkflow], activities: activities.fetch(:brain)),
          Temporalio::Worker.new(client: @client, task_queue: Catalog::CONTROL_QUEUE,
                                 activities: activities.fetch(:control)),
          Temporalio::Worker.new(client: @client, task_queue: Catalog.sandbox_queue(run_id),
                                 activities: activities.fetch(:sandbox))
        ]
      end

      # The pending row names the workflow and its namespace (this command's own), so a
      # reaper sharing the Postgres registry asks Temporal about this run's workflow instead
      # of guessing from a gateway audit it never wrote (design §8.7).
      sig { params(store: Registry::Store, input: Contracts::RunInput).void }
      def create_run_record(store, input)
        store.create_run(Registry::RunRecord.new(
                           run_id: input.run_id, agent: input.plan.agent, bundle_hash: input.plan.bundle_hash,
                           trigger_id: input.trigger.id, lineage: input.lineage,
                           status: Contracts::RunStatus::PENDING, started_at: input.trigger.received_at,
                           workflow_id: workflow_id(input), workflow_namespace: @client.namespace
                         ))
      end

      sig { params(input: Contracts::RunInput).returns(String) }
      def workflow_id(input)
        "fleet-test:#{input.plan.agent}:#{input.run_id}"
      end

      # Starts the workflow and answers its approval and human waits from the script until
      # it completes or the case times out. The memo names the run, as the gateway's does.
      sig { params(input: Contracts::RunInput, script: Script).returns(T.nilable(Contracts::RunOutcome)) }
      def execute(input, script)
        handle = @client.start_workflow(Workflows::AgentRunWorkflow, input.to_h,
                                        id: workflow_id(input), task_queue: Catalog::BRAIN_QUEUE,
                                        memo: { "run_id" => input.run_id })
        waiter = Thread.new { handle.result }
        waiter.report_on_exception = false
        deadline = now_ms + @timeout_ms
        answered = T.let(nil, T.nilable(String))
        while waiter.join(Rational(POLL_MS, 1000)).nil?
          break terminate(handle, script) if now_ms > deadline

          answered = answer(handle, script, answered)
        end
        Contracts::RunOutcome.from_hash(T.cast(waiter.value, T::Hash[String, T.untyped]))
      rescue Temporalio::Error::WorkflowFailedError => e
        cause = e.cause
        unless cause.is_a?(Temporalio::Error::TerminatedError)
          script.problem("the workflow failed: #{(cause || e).message}")
        end
        nil
      end

      sig { params(handle: Handle, script: Script).void }
      def terminate(handle, script)
        script.problem("the run did not finish within #{@timeout_ms}ms; terminated")
        handle.terminate("fleet test timeout")
      end

      # Signals the next scripted decision or reply once per wait; a wait the case did not
      # script is a failure and cancels the run so it does not sit until its deadline.
      sig do
        params(handle: Handle, script: Script, answered: T.nilable(String))
          .returns(T.nilable(String))
      end
      def answer(handle, script, answered)
        status = T.cast(handle.query("status"), T::Hash[String, T.untyped])
        reason = status["waiting_reason"]
        key = "#{reason}:#{status['turn']}:#{status['tool_calls']}:#{status['pending_approval_id']}"
        return answered if key == answered

        case reason
        when Phase::WAITING_APPROVAL then answer_approval(handle, script, status["pending_approval_id"].to_s)
        when Phase::WAITING_HUMAN then answer_human(handle, script)
        else return answered
        end
        key
      rescue Temporalio::Error::WorkflowQueryFailedError, Temporalio::Error::RPCError
        answered # not queryable yet, or already closed
      end

      sig { params(handle: Handle, script: Script, request_id: String).void }
      def answer_approval(handle, script, request_id)
        decision = script.next_approval
        if decision.nil?
          script.problem("the run requested approval #{request_id} but the case scripts no decision")
          handle.signal("cancel")
          return
        end
        handle.signal("approval", Contracts::ApprovalDecision.new(
          request_id: request_id, approved: decision.approved, approver: decision.approver, note: decision.note
        ).to_h)
      end

      sig { params(handle: Handle, script: Script).void }
      def answer_human(handle, script)
        reply = script.next_human
        if reply.nil?
          script.problem("the run asked a human a question but the case scripts no reply")
          handle.signal("cancel")
          return
        end
        handle.signal("human_message",
                      Contracts::HumanMessage.new(from: reply.from, text: reply.text, at: Time.now.utc.iso8601).to_h)
      end

      sig { returns(Integer) }
      def now_ms
        T.cast(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond), Integer)
      end
    end
  end
end

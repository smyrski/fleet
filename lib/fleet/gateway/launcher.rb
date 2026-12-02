# typed: strict
# frozen_string_literal: true

require "temporalio/client"
require "fleet/contracts"
require "fleet/registry/records"

module Fleet
  module Gateway
    # Starts and signals AgentRunWorkflow executions through a Temporalio client.
    #
    # Conventions (design §7.3, §8.2):
    # - workflow type is the string `AgentRunWorkflow` (defined by the workflows component)
    # - workflow id is `agent:<team>/<name>:<dedupe_key>`, so dedupe is workflow-id reuse
    # - the single argument is `RunInput#to_h`
    # - `USE_EXISTING` makes a duplicate trigger attach to the running execution; the memo
    #   carries the owning run id so the gateway can report which run won.
    # - `ALLOW_DUPLICATE` (Temporal's default, stated here on purpose) lets the same dedupe
    #   key start again once its execution closed: an alert that resolves and re-fires is a
    #   new incident and gets a new run. A re-sent copy of the *same* event is stopped
    #   earlier, by the ingress's event-id receipt, not by Temporal.
    class Launcher
      extend T::Sig

      WORKFLOW = "AgentRunWorkflow"
      USE_EXISTING = Temporalio::WorkflowIDConflictPolicy::USE_EXISTING
      ALLOW_DUPLICATE = Temporalio::WorkflowIDReusePolicy::ALLOW_DUPLICATE
      SIGNALS = %w[human_message approval cancel pause resume trigger_update].freeze

      class StartResult < T::Struct
        include Contracts::Serializable

        const :run_id, String       # the run that owns the workflow (existing one when deduplicated)
        const :workflow_id, String
        const :started, T::Boolean  # false when an execution with this id was already running
      end

      sig { params(agent: Contracts::AgentRef, dedupe_key: String).returns(String) }
      def self.workflow_id(agent, dedupe_key)
        "agent:#{agent}:#{dedupe_key}"
      end

      sig { params(client: Temporalio::Client, task_queue: String, bundle_root: T.nilable(String)).void }
      def initialize(client:, task_queue: "brain", bundle_root: nil)
        @client = client
        @task_queue = task_queue
        @bundle_root = bundle_root
      end

      # The Temporal namespace runs start in; the gateway records it on each run row so the
      # reaper asks the right namespace (design §8.7).
      sig { returns(String) }
      def namespace
        @client.namespace
      end

      sig do
        params(run_id: String, version: Registry::AgentVersionRecord, event: Contracts::TriggerEvent)
          .returns(Contracts::RunInput)
      end
      def build_run_input(run_id:, version:, event:)
        Contracts::RunInput.new(run_id: run_id, plan: version.plan, trigger: event,
                                lineage: Contracts::Lineage.new(root_run_id: run_id),
                                bundle_uri: bundle_uri(version.bundle_uri))
      end

      sig { params(run_input: Contracts::RunInput).returns(StartResult) }
      def start(run_input)
        workflow_id = self.class.workflow_id(run_input.trigger.agent, run_input.trigger.dedupe_key)
        memo = { "run_id" => run_input.run_id, "agent" => run_input.trigger.agent.to_s,
                 "trigger_id" => run_input.trigger.id }
        handle = @client.start_workflow(WORKFLOW, run_input.to_h, id: workflow_id, task_queue: @task_queue,
                                                                  id_conflict_policy: USE_EXISTING,
                                                                  id_reuse_policy: ALLOW_DUPLICATE, memo: memo)
        owner = owning_run_id(handle) || run_input.run_id
        StartResult.new(run_id: owner, workflow_id: workflow_id, started: owner == run_input.run_id)
      end

      # Delivers a signal; false when no such workflow exists (already closed or never started).
      sig { params(workflow_id: String, name: String, payload: T.untyped).returns(T::Boolean) }
      def signal(workflow_id, name, payload)
        @client.workflow_handle(workflow_id).signal(name, payload)
        true
      rescue Temporalio::Error::RPCError => e
        raise unless e.code == Temporalio::Error::RPCError::Code::NOT_FOUND

        false
      end

      private

      # The SDK does not surface the server's `started` flag, so the memo written at start
      # tells us which run owns the execution.
      sig { params(handle: Temporalio::Client::WorkflowHandle).returns(T.nilable(String)) }
      def owning_run_id(handle)
        memo = handle.describe.memo
        value = memo && memo["run_id"]
        value.is_a?(String) ? value : nil
      end

      # Bundle URIs with a scheme are used as-is; relative paths resolve under the bundle root.
      sig { params(uri: String).returns(String) }
      def bundle_uri(uri)
        return uri if @bundle_root.nil? || uri.include?("://")

        "file://#{File.expand_path(uri, @bundle_root)}"
      end
    end
  end
end

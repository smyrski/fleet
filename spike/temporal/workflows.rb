# typed: false
# frozen_string_literal: true

require "temporalio/workflow"
require_relative "activities"

module Spike
  # Signals, queries, updates, and an update validator on one workflow.
  class HandlersWorkflow < Temporalio::Workflow::Definition
    def initialize
      super
      @events = []
      @done = false
    end

    def execute
      Temporalio::Workflow.wait_condition { @done }
      @events
    end

    workflow_signal
    def record(event)
      @events << "signal:#{event}"
    end

    workflow_signal
    def finish
      @done = true
    end

    workflow_query_attr_reader :events

    workflow_update
    def add(event)
      @events << "update:#{event}"
      @events.size
    end

    workflow_update_validator :add
    def validate_add(event)
      raise ArgumentError, "event must not be blank" if event.to_s.empty?
    end
  end

  class EchoChildWorkflow < Temporalio::Workflow::Definition
    def execute(value)
      "child:#{value}"
    end
  end

  class LongChildWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.sleep(3600)
      "never"
    end
  end

  # Runs one child to completion, then starts a long child with TERMINATE parent close
  # policy and waits forever. The runner terminates the parent and checks the child died.
  class ParentWorkflow < Temporalio::Workflow::Definition
    def initialize
      super
      @child_result = nil
    end

    def execute(long_child_id)
      @child_result = Temporalio::Workflow.execute_child_workflow(
        EchoChildWorkflow, "hi", id: "#{long_child_id}-echo"
      )
      Temporalio::Workflow.start_child_workflow(
        LongChildWorkflow, id: long_child_id,
                           parent_close_policy: Temporalio::Workflow::ParentClosePolicy::TERMINATE
      )
      Temporalio::Workflow.wait_condition { false }
    end

    workflow_query_attr_reader :child_result
  end

  # Continues-as-new after every tick signal until the carried total reaches the target.
  # Proves state carry-over, signal delivery to the new run, and handler draining.
  class ContinueAsNewWorkflow < Temporalio::Workflow::Definition
    def initialize
      super
      @ticks = 0
    end

    def execute(state)
      Temporalio::Workflow.wait_condition { @ticks.positive? }
      total = state["total"] + @ticks
      runs = state["runs"] + [Temporalio::Workflow.info.run_id]
      if total >= state["target"]
        return { "total" => total, "runs" => runs,
                 "history_length" => Temporalio::Workflow.current_history_length,
                 "can_suggested" => Temporalio::Workflow.continue_as_new_suggested }
      end
      Temporalio::Workflow.wait_condition { Temporalio::Workflow.all_handlers_finished? }
      raise Temporalio::Workflow::ContinueAsNewError.new(
        { "total" => total, "runs" => runs, "target" => state["target"] }
      )
    end

    workflow_signal
    def tick
      @ticks += 1
    end
  end

  # Code-level versioning with patched/deprecate_patch.
  class PatchedWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.patched("spike-v2") ? "v2" : "v1"
    end
  end

  class EchoWorkflow < Temporalio::Workflow::Definition
    def execute(value)
      "echo:#{value}"
    end
  end

  # Starts a heartbeating activity; the runner cancels the workflow. The workflow waits
  # for the activity to acknowledge cancellation and then completes normally with details.
  class CancelActivityWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.execute_activity(
        HeartbeatActivity, 120,
        start_to_close_timeout: 180, heartbeat_timeout: 5,
        cancellation_type: Temporalio::Workflow::ActivityCancellationType::WAIT_CANCELLATION_COMPLETED
      )
      "activity completed (unexpected)"
    rescue Temporalio::Error::ActivityError => e
      "activity reported: #{e.cause&.message}"
    rescue Temporalio::Error::CanceledError => e
      "workflow canceled before activity acknowledged: #{e.message}"
    end
  end

  # Routes an activity to an arbitrary task queue (the per-run sandbox queue pattern).
  class RoutedWorkflow < Temporalio::Workflow::Definition
    def execute(queue)
      Temporalio::Workflow.execute_activity(SandboxActivity, "ok", task_queue: queue,
                                                                   start_to_close_timeout: 30)
    end
  end

  # Reports the worker deployment version it ran under (nil when unversioned).
  class VersionedWorkflow < Temporalio::Workflow::Definition
    def execute
      v = Temporalio::Workflow.current_deployment_version
      v ? "#{v.deployment_name}.#{v.build_id}" : "unversioned"
    end
  end
end

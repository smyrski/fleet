# typed: false
# frozen_string_literal: true

require "logger"
require "securerandom"
require "temporalio/testing"
require "temporalio/worker"
require "temporalio/client"
require "fleet/workflows"
require_relative "loop_helpers"
require_relative "workflow_fakes"

# A local Temporal dev server plus brain, sandbox and control workers running the fake
# activities. Started lazily on first use and shut down at process exit, so specs need no
# before/after(:all) hooks.
module TemporalHarness
  module_function

  def env
    @env ||= begin
      environment = Temporalio::Testing::WorkflowEnvironment.start_local(logger: Logger.new(IO::NULL))
      client = environment.client
      workers = [
        Temporalio::Worker.new(client: client, task_queue: "brain", workflows: [Fleet::Workflows::AgentRunWorkflow],
                               activities: WorkflowFakes::BRAIN),
        *%w[run_1 run_1_s1 run_1_s2 run_1_s3].map do |run|
          Temporalio::Worker.new(client: client, task_queue: "sandbox-#{run}", activities: WorkflowFakes::SANDBOX)
        end,
        Temporalio::Worker.new(client: client, task_queue: "control", activities: WorkflowFakes::CONTROL)
      ]
      stop = Queue.new
      thread = Thread.new { Temporalio::Worker.run_all(*workers) { stop.pop } }
      at_exit do
        stop << :done
        thread.join
        environment.shutdown
      end
      environment
    end
  end

  def client
    env.client
  end

  # Starts AgentRunWorkflow for the input; with `signal` it uses signal-with-start so the
  # signal reaches the workflow before its first task.
  def start_run(input, carried = nil, signal: nil, signal_args: [])
    args = carried ? [input.to_h, carried] : [input.to_h]
    id = "agent:#{input.plan.agent}:#{SecureRandom.hex(4)}"
    workflow = Fleet::Workflows::AgentRunWorkflow
    return client.start_workflow(workflow, *args, id: id, task_queue: "brain") unless signal

    op = Temporalio::Client::WithStartWorkflowOperation.new(
      workflow, *args, id: id, task_queue: "brain",
                       id_conflict_policy: Temporalio::WorkflowIDConflictPolicy::USE_EXISTING
    )
    client.signal_with_start_workflow(signal, *signal_args, start_workflow_operation: op)
    op.workflow_handle
  end

  def wait_for(timeout: 15)
    deadline = Time.now + timeout
    loop do
      return if yield
      raise "timed out waiting" if Time.now > deadline

      sleep 0.05
    end
  end

  def finish_call(id = "fin", summary: "done")
    LoopHelpers.tc(id, "finish", { "summary" => summary })
  end
end

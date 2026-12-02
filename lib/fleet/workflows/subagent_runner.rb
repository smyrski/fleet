# typed: strict
# frozen_string_literal: true

require "temporalio/cancellation"
require "temporalio/error"
require "temporalio/workflow"
require "fleet/contracts"
require "fleet/workflows/activity_catalog"
require "fleet/workflows/commands"
require "fleet/workflows/subagents"

module Fleet
  module Workflows
    # Runs the subagent commands inside the parent workflow (design §12): the OpenAPPA
    # hooks on the parent's sandbox, the child's preparation, its start as a Temporal child
    # workflow, its settlement and its stop. Each child is watched by a workflow future that
    # reports its end to Subagents, so the parent loop goes on while children run.
    #
    # Children are started with the Temporal defaults the design asks for: parent close
    # policy TERMINATE and cancellation type WAIT_CANCELLATION_COMPLETED, under a
    # cancellation linked to the workflow's, so cancelling the parent cancels the tree and
    # waits for each child's own cleanup (its sandbox stop and terminal status).
    class SubagentRunner
      extend T::Sig

      Catalog = ActivityCatalog
      Payload = T.type_alias { T::Hash[String, T.untyped] }
      Activity = T.type_alias { T.proc.params(name: String, payload: Payload).returns(Payload) }
      WORKFLOW = "AgentRunWorkflow"

      # One started child: its handle and the proc that cancels it.
      class Child < T::Struct
        const :handle, Temporalio::Workflow::ChildWorkflowHandle
        const :cancel, T.proc.void
      end

      sig { params(subagents: Subagents, activity: Activity).void }
      def initialize(subagents:, activity:)
        @subagents = subagents
        @activity = activity
        @children = T.let({}, T::Hash[String, Child])
      end

      sig { params(cmd: Commands::Any).void }
      def run(cmd)
        case cmd
        when Commands::CheckBuiltin then check(cmd)
        when Commands::SpawnSubagent then spawn(cmd)
        when Commands::CollectSubagent then collect(cmd)
        when Commands::CancelSubagents then cancel(cmd)
        else report(T.cast(cmd, Commands::ReportBuiltin))
        end
      end

      # The ensure path of a parent that did not finish normally (failed, or canceled by
      # Temporal): every child still running is cancelled and given the stop grace to
      # clean up before the parent closes over it.
      sig { void }
      def stop_all
        running = @children.select { |run_id, _| live?(run_id) }
        return if running.empty?

        running.each_value { |child| child.cancel.call }
        detached = Temporalio::Cancellation.new
        Temporalio::Workflow::Future.any_of(
          Temporalio::Workflow::Future.new { Temporalio::Workflow.sleep(@subagents.grace, cancellation: detached) },
          Temporalio::Workflow::Future.new do
            Temporalio::Workflow.wait_condition(cancellation: detached) { running.keys.none? { |id| live?(id) } }
          end
        ).wait
      end

      private

      sig { params(cmd: Commands::CheckBuiltin).void }
      def check(cmd)
        out = @activity.call(Catalog::TOOL_BUILTIN_CALL, cmd.input.to_h)
        @subagents.checked(Contracts::ToolInvokeOutput.from_hash(out))
      rescue Temporalio::Error::ActivityError => e
        @subagents.check_failed(message(e))
      end

      sig { params(cmd: Commands::ReportBuiltin).void }
      def report(cmd)
        out = @activity.call(Catalog::TOOL_BUILTIN_RESULT, cmd.input.to_h)
        @subagents.reported(Contracts::ToolInvokeOutput.from_hash(out))
      rescue Temporalio::Error::ActivityError => e
        @subagents.report_failed(message(e))
      end

      # subagent.prepare, then the child workflow. A child that cannot be started fails the
      # spawn call; its pending run row is closed by the reaper (the workflow never ran).
      sig { params(cmd: Commands::SpawnSubagent).void }
      def spawn(cmd)
        out = Payloads::SubagentPrepareOutput.from_hash(@activity.call(Catalog::SUBAGENT_PREPARE, cmd.input.to_h))
        start(out)
        @subagents.started(out)
      rescue Temporalio::Error::ActivityError, Temporalio::Error::WorkflowAlreadyStartedError => e
        @subagents.spawn_failed(message(e))
      end

      sig { params(out: Payloads::SubagentPrepareOutput).void }
      def start(out)
        input = out.run_input
        run_id = input.run_id
        cancellation, cancel = T.unsafe(Temporalio::Cancellation.new(Temporalio::Workflow.cancellation))
        handle = Temporalio::Workflow.start_child_workflow(
          WORKFLOW, input.to_h, id: out.workflow_id, cancellation: cancellation,
                                memo: { "run_id" => run_id, "agent" => input.plan.agent.to_s,
                                        "parent_run_id" => input.lineage.parent_run_id }
        )
        @children[run_id] = Child.new(handle: handle, cancel: -> { cancel.call })
        Temporalio::Workflow::Future.new { watch(run_id, handle) }
      end

      sig { params(run_id: String, handle: Temporalio::Workflow::ChildWorkflowHandle).void }
      def watch(run_id, handle)
        handle.result
        @subagents.finished(run_id)
      rescue Temporalio::Error => e
        @subagents.finished(run_id, error: message(e))
      ensure
        @children.delete(run_id)
      end

      sig { params(cmd: Commands::CollectSubagent).void }
      def collect(cmd)
        run_id = cmd.input.run_id
        out = @activity.call(Catalog::SUBAGENT_COLLECT, cmd.input.to_h)
        @subagents.collected(run_id, Payloads::SubagentCollectOutput.from_hash(out))
      rescue Temporalio::Error::ActivityError => e
        @subagents.collect_failed(cmd.input.run_id, message(e))
      end

      # The graceful stop is the child's own `cancel` signal; a child that already closed
      # cannot take it, which is fine.
      sig { params(cmd: Commands::CancelSubagents).void }
      def cancel(cmd)
        cmd.run_ids.each do |run_id|
          child = @children[run_id]
          next if child.nil?

          if cmd.hard
            child.cancel.call
          else
            begin
              child.handle.signal("cancel")
            rescue Temporalio::Error => e
              Temporalio::Workflow.logger.warn("subagent #{run_id} did not take the cancel signal: #{message(e)}")
            end
          end
        end
      end

      sig { params(run_id: String).returns(T::Boolean) }
      def live?(run_id) = @children.key?(run_id)

      sig { params(error: Exception).returns(String) }
      def message(error) = (error.cause || error).message
    end
  end
end

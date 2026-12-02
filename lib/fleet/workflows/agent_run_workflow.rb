# typed: strict
# frozen_string_literal: true

require "temporalio/workflow"
require "fleet/contracts"
require "fleet/workflows/agent_loop"
require "fleet/workflows/cleanup"
require "fleet/workflows/executor"

module Fleet
  module Workflows
    # Thin Temporal adapter around AgentLoop (design §8.2): the Executor runs each command
    # as an activity, signals and queries map onto the loop, and the sandbox is stopped in
    # an ensure path.
    #
    # Started by the gateway as `AgentRunWorkflow` with `[run_input_hash]` on task queue
    # "brain"; a continued run receives `[run_input_hash, { "state" => ..., "options" => ... }]`.
    class AgentRunWorkflow < Temporalio::Workflow::Definition
      extend T::Sig

      workflow_name "AgentRunWorkflow"
      workflow_failure_exception_type StandardError

      Payload = T.type_alias { T::Hash[String, T.untyped] }

      sig { void }
      def initialize
        super
        @loop = T.let(nil, T.nilable(AgentLoop))
        @executor = T.let(nil, T.nilable(Executor))
        @run_id = T.let("", String)
        @buffered = T.let([], T::Array[T.proc.params(loop: AgentLoop).void])
      end

      sig { params(run_input_hash: Payload, carried: T.nilable(Payload)).returns(Payload) }
      def execute(run_input_hash, carried = nil)
        input = Contracts::RunInput.from_hash(run_input_hash)
        @run_id = input.run_id
        carried ||= {}
        options = carried["options"] ? AgentLoop::Options.from_hash(carried["options"]) : AgentLoop::Options.new
        state = carried["state"] ? State.from_hash(carried["state"]) : nil
        loop = AgentLoop.new(input, state: state, options: options, clock: -> { Temporalio::Workflow.now.to_f })
        @loop = loop
        executor = Executor.new(loop: loop, run_id: @run_id, run_input_hash: run_input_hash, options: options)
        @executor = executor
        @buffered.each { |blk| blk.call(loop) }
        @buffered.clear
        executor.run
      ensure
        cleanup
      end

      # ---- signals and queries ----------------------------------------------------------

      workflow_signal
      sig { params(message: Payload).void }
      def human_message(message)
        with_loop { |l| l.human_message(Contracts::HumanMessage.from_hash(message)) }
      end

      workflow_signal
      sig { params(decision: Payload).void }
      def approval(decision)
        with_loop { |l| l.approval_decided(Contracts::ApprovalDecision.from_hash(decision)) }
      end

      # cancel, pause and resume carry nothing, but the gateway (API, Slack, UI) forwards a
      # JSON body with every signal, so they take and ignore one argument; without it the
      # signal fails the workflow task.
      workflow_signal
      sig { params(_payload: T.untyped).void }
      def cancel(_payload = nil)
        with_loop(&:request_cancel)
      end

      workflow_signal
      sig { params(_payload: T.untyped).void }
      def pause(_payload = nil)
        with_loop(&:pause)
      end

      workflow_signal
      sig { params(_payload: T.untyped).void }
      def resume(_payload = nil)
        with_loop(&:resume)
      end

      workflow_signal
      sig { params(payload: Payload).void }
      def trigger_update(payload)
        with_loop { |l| l.trigger_update(payload) }
      end

      workflow_query
      sig { returns(Payload) }
      def status
        current = @loop
        current ? current.status : { "phase" => "starting" }
      end

      workflow_query
      sig { returns(Payload) }
      def cost
        current = @loop
        current ? current.cost : {}
      end

      private

      # Signals can arrive before `execute` builds the loop; they are replayed onto it.
      sig { params(blk: T.proc.params(loop: AgentLoop).void).void }
      def with_loop(&blk)
        current = @loop
        if current
          blk.call(current)
        else
          @buffered << blk
        end
      end

      # Runs when the workflow body ends for any reason other than continue-as-new.
      sig { void }
      def cleanup
        loop = @loop
        executor = @executor
        return if loop.nil? || executor.nil? || executor.continuing

        # Children first: a parent that closes over them would terminate them mid-cleanup.
        executor.stop_subagents
        Cleanup.run(
          run_id: @run_id, state: loop.state, canceled: Temporalio::Workflow.cancellation.canceled?,
          call: ->(name, payload) { executor.detached_activity(name, payload) },
          log: ->(message) { Temporalio::Workflow.logger.warn(message) }
        )
      end
    end
  end
end

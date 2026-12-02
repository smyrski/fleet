# typed: strict
# frozen_string_literal: true

require "temporalio/activity"
require "temporalio/client"
require "temporalio/workflow"
require "sorbet-runtime"
require "fleet/rollout"

module Fleet
  module Control
    # The automatic side of canary rollouts (design §6): a Temporal Schedule runs
    # `RolloutSweepWorkflow` every `FLEET_ROLLOUT_SWEEP_SECONDS` (default 60), whose one
    # activity applies Rollout::Criteria to every active rollout with `auto` on. Decisions
    # are conditional writes in the registry, so an overlapping manual decision or a second
    # control replica never decides a rollout twice.
    module Rollouts
      extend T::Sig

      SCHEDULE_ID = "fleet-rollout-sweep"
      DEFAULT_INTERVAL_SECONDS = 60
      INTERVAL_ENV = "FLEET_ROLLOUT_SWEEP_SECONDS"

      sig { params(env: T::Hash[String, T.nilable(String)]).returns(Integer) }
      def self.interval_seconds(env)
        raw = env[INTERVAL_ENV].to_s.strip
        return DEFAULT_INTERVAL_SECONDS if raw.empty?

        value = Integer(raw, 10)
        raise ArgumentError, "#{INTERVAL_ENV} must be a positive integer" unless value.positive?

        value
      end

      # Creates the sweep schedule unless it exists; returns its handle either way.
      sig { params(client: Temporalio::Client, every: Integer).returns(Temporalio::Client::ScheduleHandle) }
      def self.ensure_schedule(client, every: DEFAULT_INTERVAL_SECONDS)
        schedule = Temporalio::Client::Schedule.new(
          action: Temporalio::Client::Schedule::Action::StartWorkflow.new(
            RolloutSweepWorkflow, id: "#{SCHEDULE_ID}-run", task_queue: RolloutSweepWorkflow::TASK_QUEUE,
                                  execution_timeout: [every, RolloutSweepWorkflow::SWEEP_TIMEOUT_SECONDS].max
          ),
          spec: Temporalio::Client::Schedule::Spec.new(
            intervals: [Temporalio::Client::Schedule::Spec::Interval.new(every: every)]
          ),
          policy: Temporalio::Client::Schedule::Policy.new(overlap: Temporalio::Client::Schedule::OverlapPolicy::SKIP)
        )
        client.create_schedule(SCHEDULE_ID, schedule)
      rescue Temporalio::Error::ScheduleAlreadyRunningError
        client.schedule_handle(SCHEDULE_ID)
      end
    end

    # `rollout.sweep`: one pass over the active rollouts. Returns what it decided.
    class RolloutSweepActivity < Temporalio::Activity::Definition
      extend T::Sig

      activity_name "rollout.sweep"

      sig { params(manager: Rollout::Manager).void }
      def initialize(manager:)
        super()
        @manager = manager
      end

      sig { params(_raw: T.untyped).returns(T::Hash[String, T.untyped]) }
      def execute(_raw = nil)
        { "decided" => @manager.sweep.map do |status|
          { "rollout_id" => status.rollout.id, "agent" => status.rollout.agent.to_s,
            "decision" => status.decision, "reason" => status.reason }
        end }
      end
    end

    class RolloutSweepWorkflow < Temporalio::Workflow::Definition
      extend T::Sig

      workflow_name "RolloutSweepWorkflow"

      TASK_QUEUE = "control"
      SWEEP_TIMEOUT_SECONDS = 60

      sig { params(_input: T.untyped).returns(T.untyped) }
      def execute(_input = nil)
        Temporalio::Workflow.execute_activity(
          "rollout.sweep", {}, task_queue: TASK_QUEUE, start_to_close_timeout: SWEEP_TIMEOUT_SECONDS,
                               retry_policy: Temporalio::RetryPolicy.new(max_attempts: 1)
        )
      end
    end
  end
end

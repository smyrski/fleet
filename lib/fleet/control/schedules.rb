# typed: strict
# frozen_string_literal: true

require "temporalio/client"
require "sorbet-runtime"
require "fleet/control/reaper"

module Fleet
  module Control
    # Temporal Schedules owned by the control plane.
    module Schedules
      extend T::Sig

      REAPER_SCHEDULE_ID = "fleet-reaper"
      REAPER_INTERVAL_SECONDS = 300

      # Creates the reaper schedule (every 5 minutes, design §8.7) if it does not exist and
      # returns its handle either way.
      sig { params(client: Temporalio::Client).returns(Temporalio::Client::ScheduleHandle) }
      def self.ensure_reaper(client)
        schedule = Temporalio::Client::Schedule.new(
          action: Temporalio::Client::Schedule::Action::StartWorkflow.new(
            ReaperWorkflow, id: "#{REAPER_SCHEDULE_ID}-run", task_queue: ReaperWorkflow::TASK_QUEUE,
                            execution_timeout: REAPER_INTERVAL_SECONDS
          ),
          spec: Temporalio::Client::Schedule::Spec.new(
            intervals: [Temporalio::Client::Schedule::Spec::Interval.new(every: REAPER_INTERVAL_SECONDS)]
          ),
          policy: Temporalio::Client::Schedule::Policy.new(
            overlap: Temporalio::Client::Schedule::OverlapPolicy::SKIP
          )
        )
        client.create_schedule(REAPER_SCHEDULE_ID, schedule)
      rescue Temporalio::Error::ScheduleAlreadyRunningError
        client.schedule_handle(REAPER_SCHEDULE_ID)
      end
    end
  end
end

# typed: false
# frozen_string_literal: true

require "temporalio/activity"

module Spike
  # Heartbeats until canceled or the deadline passes. Re-raises CanceledError with the beat count
  # when the server delivers cancellation through a heartbeat response, which is the path the sandbox worker
  # relies on to kill a running CLI command.
  class HeartbeatActivity < Temporalio::Activity::Definition
    def execute(seconds)
      ctx = Temporalio::Activity::Context.current
      beats = 0
      deadline = Time.zone.now + seconds
      while Time.zone.now < deadline
        ctx.heartbeat(beats)
        beats += 1
        sleep 0.2
      end
      { "canceled" => false, "beats" => beats }
    rescue Temporalio::Error::CanceledError
      # The SDK raises in the activity thread once a heartbeat response carries the cancel.
      raise Temporalio::Error::CanceledError, "canceled after #{beats} heartbeats"
    end
  end

  # Reports which task queue it ran on. Used to prove per-run task-queue routing.
  class SandboxActivity < Temporalio::Activity::Definition
    def execute(input)
      "#{Temporalio::Activity::Context.current.info.task_queue}:#{input}"
    end
  end
end

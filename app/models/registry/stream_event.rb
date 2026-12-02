# typed: strict
# frozen_string_literal: true

module Registry
  # One event of a run's live stream (design §17); `payload` is JSON.
  class StreamEvent < Row
    self.table_name = "run_stream_events"
  end
end

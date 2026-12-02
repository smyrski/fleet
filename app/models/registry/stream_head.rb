# typed: strict
# frozen_string_literal: true

module Registry
  # The last stream seq handed out for a run; its row lock orders a run's appends.
  class StreamHead < Row
    self.table_name = "run_stream_heads"
    self.primary_key = "run_id"
  end
end

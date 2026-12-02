# typed: strict
# frozen_string_literal: true

module Registry
  # Transcript message (design §8.3); `tool_calls` is JSON.
  class Message < Row
    self.table_name = "messages"
    self.primary_key = "id"
  end
end

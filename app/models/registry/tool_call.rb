# typed: strict
# frozen_string_literal: true

module Registry
  # One tool invocation keyed by idempotency key (design §8.4); `call` and `decision` are JSON.
  class ToolCall < Row
    self.table_name = "tool_calls"
    self.primary_key = "idempotency_key"
  end
end

# typed: strict
# frozen_string_literal: true

module Registry
  # A database poller's durable position (design §7.4), compare-and-set on `version`.
  class Cursor < Row
    self.table_name = "cursors"
    self.primary_key = "key"
  end
end

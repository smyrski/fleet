# typed: strict
# frozen_string_literal: true

module Registry
  # Approval request and decision (design §14); both are JSON, keyed by request id.
  class Approval < Row
    self.table_name = "approvals"
    self.primary_key = "request_id"
  end
end

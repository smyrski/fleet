# typed: strict
# frozen_string_literal: true

module Registry
  # Append-only audit trail (design §16); `detail` is JSON.
  class AuditEvent < Row
    self.table_name = "audit_events"
  end
end

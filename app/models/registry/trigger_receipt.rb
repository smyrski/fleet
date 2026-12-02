# typed: strict
# frozen_string_literal: true

module Registry
  # One row per trigger event that started a run (design §8.8a "trigger events are
  # idempotent on event id"): the primary key makes a re-sent event lose the insert, so it
  # never starts a second run while the receipt is inside the gateway's dedupe window.
  class TriggerReceipt < Row
    self.table_name = "trigger_receipts"
    self.primary_key = "event_id"
  end
end

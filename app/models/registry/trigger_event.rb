# typed: strict
# frozen_string_literal: true

module Registry
  # Every accepted or rejected trigger (design §7.3, §16); `event` is the TriggerEvent as JSON.
  class TriggerEvent < Row
    self.table_name = "trigger_events"
    self.primary_key = "event_id"
  end
end

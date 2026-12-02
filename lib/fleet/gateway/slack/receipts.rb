# typed: strict
# frozen_string_literal: true

require "active_record"
require "sorbet-runtime"
require "fleet/registry"
require "fleet/registry/active_record_store/rows"

module Fleet
  module Gateway
    module Slack
      # Exactly-once handling of Slack deliveries across gateway replicas (design §8.8a): the
      # Slack event id becomes a trigger event `slack:<event_id>` and the registry's primary
      # key decides which replica owns it. Slack retries and duplicate deliveries lose the
      # insert and are dropped. Rails-only: it needs the ActiveRecord registry's unique key.
      module Receipts
        extend T::Sig

        sig { params(event_id: String).returns(String) }
        def self.trigger_id(event_id)
          "slack:#{event_id}"
        end

        # Inserts the record; false when the event id was already claimed.
        sig { params(record: Registry::TriggerEventRecord).returns(T::Boolean) }
        def self.claim(record)
          row = Registry::ActiveRecordStore::Rows.trigger_event_row(record)
          # A savepoint keeps the surrounding transaction (if any) usable after the conflict.
          ::Registry::TriggerEvent.transaction(requires_new: true) { ::Registry::TriggerEvent.create!(row) }
          true
        rescue ActiveRecord::RecordNotUnique
          false
        end
      end
    end
  end
end

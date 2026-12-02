# typed: false
# frozen_string_literal: true

# The trigger-event receipt is the event's idempotency token (design §7.3 step 4, §8.8a).
# `consumed_at_ms` is set once Temporal confirmed a workflow for the receipt's run; until
# then the receipt is only claimed, and a re-sent copy of the event re-issues the start for
# the same run. `restarting_at_ms` is the lease a re-send takes for that restart, so two
# copies do not both restart it and the reaper leaves the pending run open meanwhile. Both
# are epoch milliseconds, null until set.
class AddConsumptionToTriggerReceipts < ActiveRecord::Migration[8.1]
  def change
    change_table :trigger_receipts, bulk: true do |t|
      t.bigint :consumed_at_ms
      t.bigint :restarting_at_ms
    end
  end
end

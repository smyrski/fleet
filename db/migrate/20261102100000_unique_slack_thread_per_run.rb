# typed: false
# frozen_string_literal: true

# At most one `slack.thread` audit event per run (design §14, §8.8a): the gateway and the
# control worker's Slack sink can both record a run's thread, and the registry, not a
# check-then-insert, decides which one wins (Registry::Store#record_audit_once).
class UniqueSlackThreadPerRun < ActiveRecord::Migration[8.1]
  def change
    add_index :audit_events, :run_id, unique: true, where: "kind = 'slack.thread'",
                                      name: "index_audit_events_one_slack_thread_per_run"
  end
end

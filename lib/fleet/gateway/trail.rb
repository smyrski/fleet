# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/registry"

module Fleet
  module Gateway
    # What the gateway writes about each trigger event (design §16: audit): its
    # `trigger_events` row and the audit rows of the run it touched, with the event's id,
    # source and dedupe key on each and its caller as the actor.
    class Trail
      extend T::Sig

      sig { params(store: Registry::Store).void }
      def initialize(store)
        @store = store
      end

      sig do
        params(event: Contracts::TriggerEvent, accepted: T::Boolean, run_id: T.nilable(String), reason: String).void
      end
      def record(event, accepted:, run_id: nil, reason: "")
        @store.record_trigger_event(Registry::TriggerEventRecord.new(event: event, accepted: accepted, run_id: run_id,
                                                                     reason: reason))
      end

      sig do
        params(run_id: T.nilable(String), kind: String, event: Contracts::TriggerEvent, now: String,
               detail: T::Hash[String, T.untyped]).void
      end
      def audit(run_id, kind, event, now, detail)
        base = { "trigger_id" => event.id, "source" => event.source, "dedupe_key" => event.dedupe_key }
        @store.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: kind,
                                                     actor: "#{event.caller.type}:#{event.caller.id}",
                                                     detail: base.merge(detail), created_at: now))
      end
    end
  end
end

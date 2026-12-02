# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"
require "fleet/registry"

module Fleet
  module Control
    # Where each run's sandbox lives, keyed by run id, so the reaper and a retried
    # `sandbox.stop` can find it without a RunRecord field. The registry's blob store is
    # content-addressed (no keyed put), so the index rides on audit events of kind
    # `sandbox.index`: the latest event for a run is its current entry, and a cleared entry
    # is an event with `cleared: true`. Audit rows are append-only, which also leaves the
    # full sandbox history of a run in the trail.
    class SandboxIndex
      extend T::Sig

      KIND = "sandbox.index"

      class Entry < T::Struct
        include Contracts::Serializable

        const :run_id, String
        const :sandbox_id, String
        const :mode, String
        const :task_queue, String
        const :accessor, T.nilable(String), default: nil
        const :recorded_at, String
      end

      sig { params(store: Registry::Store, clock: T.proc.returns(Time)).void }
      def initialize(store:, clock: -> { Time.now.utc })
        @store = store
        @clock = clock
      end

      sig { params(entry: Entry).void }
      def record(entry)
        @store.record_audit(Registry::AuditEvent.new(run_id: entry.run_id, kind: KIND, detail: entry.to_h,
                                                     created_at: entry.recorded_at))
      end

      sig { params(run_id: String).returns(T.nilable(Entry)) }
      def lookup(run_id)
        event = @store.audit_for_run(run_id).reverse.find { |e| e.kind == KIND }
        return nil if event.nil? || event.detail["cleared"]

        Entry.from_hash(event.detail)
      end

      sig { params(run_id: String).void }
      def clear(run_id)
        now = @clock.call.iso8601
        @store.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: KIND,
                                                     detail: { "cleared" => true, "recorded_at" => now },
                                                     created_at: now))
      end
    end
  end
end

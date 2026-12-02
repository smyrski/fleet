# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/registry/records"

module Fleet
  module Siem
    # One audit row with the id the registry gave it: ids only grow, so the id is the SIEM
    # cursor's position and the record's idempotency key.
    class Entry < T::Struct
      const :id, Integer
      const :event, Registry::AuditEvent
    end

    # Where the exporter reads the audit trail and keeps its cursor (design §16: the audit
    # trail is exported to the SIEM). The Postgres implementation is
    # Registry::ActiveRecordStore::SiemFeed.
    module Feed
      extend T::Sig
      extend T::Helpers

      interface!

      # Runs the block with the sink's cursor (the last delivered id) while holding the
      # sink's exclusive claim, and stores the id the block returns; an exception in the
      # block leaves the cursor where it was. False, without running the block, when another
      # exporter holds the claim. A sink's first claim creates its cursor at 0 (the whole
      # trail), or with `from_latest` at the newest audit id (only what comes after).
      sig do
        abstract.params(sink: String, from_latest: T::Boolean, blk: T.proc.params(last_id: Integer).returns(Integer))
                .returns(T::Boolean)
      end
      def claim(sink, from_latest: false, &blk); end

      # Up to `limit` audit rows with ids above `last_id`, in id order.
      sig { abstract.params(last_id: Integer, limit: Integer).returns(T::Array[Entry]) }
      def entries_after(last_id, limit); end
    end
  end
end

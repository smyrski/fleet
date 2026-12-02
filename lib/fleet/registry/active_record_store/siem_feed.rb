# typed: strict
# frozen_string_literal: true

require "time"
require "fleet/siem/feed"
require "fleet/registry/active_record_store/rows"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # The SIEM exporter's view of the registry (Siem::Feed): audit rows by id, and the
      # sink's cursor in the `cursors` table under `siem:<sink>`, its value the last
      # delivered audit id. The claim is that row's lock, taken with SKIP LOCKED inside a
      # transaction that also stores the new position, so one exporter at a time works a
      # sink and a pass that fails rolls back to where it started. (SQLite, in tests, has
      # no row locks; the transaction alone serializes there.)
      class SiemFeed
        extend T::Sig
        include Siem::Feed

        KEY_PREFIX = "siem:"

        sig do
          override.params(sink: String, from_latest: T::Boolean, blk: T.proc.params(last_id: Integer).returns(Integer))
                  .returns(T::Boolean)
        end
        def claim(sink, from_latest: false, &blk)
          key = "#{KEY_PREFIX}#{sink}"
          # The exporter's thread borrows a connection per pass rather than holding one.
          ::Registry::Cursor.connection_pool.with_connection do
            create(key, from_latest) unless ::Registry::Cursor.exists?(key: key)
            locked(key) { |last_id| blk.call(last_id) }
          end
        end

        sig { override.params(last_id: Integer, limit: Integer).returns(T::Array[Siem::Entry]) }
        def entries_after(last_id, limit)
          ::Registry::AuditEvent.where(id: (last_id + 1)..).order(:id).limit(limit).map do |row|
            attributes = row.attributes
            Siem::Entry.new(id: attributes.fetch("id"), event: Rows.audit(attributes))
          end
        end

        private

        sig { params(key: String, blk: T.proc.params(last_id: Integer).returns(Integer)).returns(T::Boolean) }
        def locked(key, &blk)
          ::Registry::Cursor.transaction do
            row = ::Registry::Cursor.lock("FOR UPDATE SKIP LOCKED").find_by(key: key)
            next false if row.nil?

            attributes = row.attributes
            advanced = blk.call(Integer(attributes.fetch("value")))
            ::Registry::Cursor.where(key: key).update_all(value: advanced.to_s, updated_at: now,
                                                          version: attributes.fetch("version") + 1)
            true
          end
        end

        # ON CONFLICT DO NOTHING: two first claims racing keep whichever start landed first.
        sig { params(key: String, from_latest: T::Boolean).void }
        def create(key, from_latest)
          start = from_latest ? ::Registry::AuditEvent.maximum(:id).to_i : 0
          ::Registry::Cursor.insert({ "key" => key, "value" => start.to_s, "version" => 0, "updated_at" => now })
        end

        sig { returns(String) }
        def now = Time.now.utc.iso8601(3)
      end

      # The SIEM exporter's feed on this registry.
      sig { returns(SiemFeed) }
      def siem_feed = SiemFeed.new
    end
  end
end

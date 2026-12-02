# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "fleet/chargeback/feed"
require "fleet/registry/active_record_store/rows"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # The chargeback push exporter's view of the registry (Chargeback::Feed): closed
      # statements by id, and the destination's cursor in `cursors` under
      # `chargeback:<destination>`, its value the last delivered statement id. The claim is
      # that row's lock (SKIP LOCKED), held by a transaction that also stores the new
      # position and the `chargeback.exported` audit event, so one exporter at a time works
      # a destination and a failed delivery leaves both untouched. Statement ids cannot
      # commit out of order: every close takes the same lock, so no gap-grace is needed.
      class ChargebackFeed
        extend T::Sig
        include Chargeback::Feed

        KEY_PREFIX = "chargeback:"

        sig do
          override.params(destination: String, blk: T.proc.params(last_id: Integer).returns(Integer))
                  .returns(T::Boolean)
        end
        def claim(destination, &blk)
          key = "#{KEY_PREFIX}#{destination}"
          ::Registry::Cursor.connection_pool.with_connection do
            ::Registry::Cursor.insert({ "key" => key, "value" => "0", "version" => 0, "updated_at" => now })
            ::Registry::Cursor.transaction(requires_new: true) do
              row = ::Registry::Cursor.lock("FOR UPDATE SKIP LOCKED").find_by(key: key)
              next false if row.nil?

              attributes = row.attributes
              advanced = blk.call(Integer(attributes.fetch("value")))
              ::Registry::Cursor.where(key: key).update_all(value: advanced.to_s, updated_at: now,
                                                            version: attributes.fetch("version") + 1)
              true
            end
          end
        end

        sig { override.params(last_id: Integer).returns(T.nilable(Chargeback::Entry)) }
        def statement_after(last_id)
          row = ::Registry::ChargebackStatement.where(id: (last_id + 1)..).order(:id).first
          return nil if row.nil?

          attributes = row.attributes
          Chargeback::Entry.new(id: attributes.fetch("id"), digest: attributes.fetch("digest"),
                                statement: Chargeback::Statement.from_h(JSON.parse(attributes.fetch("document"))))
        end

        sig { override.params(entry: Chargeback::Entry, destination: String).void }
        def exported(entry, destination)
          statement = entry.statement
          detail = { "statement_id" => entry.id, "period" => statement.period, "team" => statement.team,
                     "destination" => destination, "idempotency_key" => statement.idempotency_key,
                     "digest" => entry.digest, "total_usd_micros" => statement.total_usd_micros }
          ::Registry::AuditEvent.create!(Rows.audit_row(AuditEvent.new(kind: "chargeback.exported", actor: "platform",
                                                                       detail: detail, created_at: now)))
        end

        private

        sig { returns(String) }
        def now = Time.now.utc.iso8601(3)
      end

      # The chargeback push exporter's feed on this registry.
      sig { returns(ChargebackFeed) }
      def chargeback_feed = ChargebackFeed.new
    end
  end
end

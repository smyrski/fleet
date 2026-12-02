# typed: strict
# frozen_string_literal: true

require "json"
require "fleet/registry/streams"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # Run streams and findings on `run_stream_events`, `run_stream_heads` and
      # `run_findings`. An append holds the run's head row lock (`SELECT ... FOR UPDATE`)
      # from reading the last seq until it commits, so two writers of one run (a retried
      # model call racing a zombie attempt, the workflow's activities) take seqs one after
      # the other and commit in that order: a reader polling `seq > n` never sees seq n+2
      # before n+1 is visible, and so never skips one. The dedupe check runs under the same
      # lock, and the partial unique index on (run_id, dedupe_key) backs it. Findings
      # versions are numbered under that lock too. On SQLite (tests) the lock is a no-op and
      # the database's single writer serializes instead.
      class Streams < Registry::Streams
        extend T::Sig

        sig do
          override.params(run_id: String, events: T::Array[NewStreamEvent], now_ms: Integer)
                  .returns(T::Array[StreamEvent])
        end
        def append(run_id, events, now_ms:)
          return [] if events.empty?

          ::Registry::StreamHead.transaction do
            last = lock_head(run_id)
            fresh = unseen(run_id, events)
            next [] if fresh.empty?

            rows = fresh.each_with_index.map { |event, i| self.class.event_row(run_id, last + i + 1, event, now_ms) }
            ::Registry::StreamEvent.insert_all!(rows)
            ::Registry::StreamHead.where(run_id: run_id).update_all(last_seq: last + rows.size)
            rows.map { |row| self.class.event(row) }
          end
        end

        sig { override.params(run_id: String, after_seq: Integer, limit: Integer).returns(T::Array[StreamEvent]) }
        def after(run_id, after_seq:, limit:)
          ::Registry::StreamEvent.where(run_id: run_id).where("seq > ?", after_seq).order(:seq).limit(limit)
                                 .map { |row| self.class.event(row.attributes) }
        end

        sig { override.params(finished_before: String, limit: Integer).returns(Integer) }
        def prune(finished_before:, limit:)
          ids = ::Registry::StreamEvent.joins("JOIN runs ON runs.run_id = run_stream_events.run_id")
                                       .where("runs.finished_at IS NOT NULL AND runs.finished_at <= ?", finished_before)
                                       .limit(limit).pluck(:id)
          ids.empty? ? 0 : ::Registry::StreamEvent.where(id: ids).delete_all
        end

        sig do
          override.params(run_id: String, idempotency_key: String, findings: T::Hash[String, T.untyped],
                          turn: Integer, tool_call_id: T.nilable(String), created_at: String).returns(FindingsRecord)
        end
        def record_findings(run_id:, idempotency_key:, findings:, turn:, tool_call_id:, created_at:) # rubocop:disable Metrics/ParameterLists
          ::Registry::StreamHead.transaction do
            lock_head(run_id)
            existing = ::Registry::Finding.find_by(idempotency_key: idempotency_key)
            next self.class.findings_record(existing.attributes) if existing

            version = (::Registry::Finding.where(run_id: run_id).maximum(:version) || 0) + 1
            row = { "run_id" => run_id, "version" => version, "idempotency_key" => idempotency_key,
                    "findings" => JSON.generate(findings), "turn" => turn, "tool_call_id" => tool_call_id,
                    "created_at" => created_at }
            ::Registry::Finding.insert!(row)
            self.class.findings_record(row)
          end
        end

        sig { override.params(run_id: String).returns(T::Array[FindingsRecord]) }
        def findings(run_id)
          ::Registry::Finding.where(run_id: run_id).order(:version).map { |row| self.class.findings_record(row.attributes) }
        end

        sig { override.params(run_ids: T::Array[String]).returns(T::Hash[String, FindingsRecord]) }
        def latest_findings(run_ids)
          return {} if run_ids.empty?

          ::Registry::Finding.where(run_id: run_ids)
                             .where("version = (SELECT MAX(f.version) FROM run_findings f " \
                                    "WHERE f.run_id = run_findings.run_id)")
                             .to_h { |row| [row.run_id, self.class.findings_record(row.attributes)] }
        end

        sig do
          params(run_id: String, seq: Integer, event: NewStreamEvent, now_ms: Integer)
            .returns(T::Hash[String, T.untyped])
        end
        def self.event_row(run_id, seq, event, now_ms)
          { "run_id" => run_id, "seq" => seq, "kind" => event.kind, "attempt" => event.attempt,
            "dedupe_key" => event.dedupe_key, "payload" => JSON.generate(event.payload), "created_at_ms" => now_ms }
        end

        sig { params(row: T::Hash[String, T.untyped]).returns(StreamEvent) }
        def self.event(row)
          StreamEvent.new(run_id: row.fetch("run_id"), seq: Integer(row.fetch("seq")), kind: row.fetch("kind"),
                          attempt: row["attempt"], payload: JSON.parse(row.fetch("payload")),
                          created_at_ms: Integer(row.fetch("created_at_ms")))
        end

        sig { params(row: T::Hash[String, T.untyped]).returns(FindingsRecord) }
        def self.findings_record(row)
          FindingsRecord.new(run_id: row.fetch("run_id"), version: Integer(row.fetch("version")),
                             idempotency_key: row.fetch("idempotency_key"), findings: JSON.parse(row.fetch("findings")),
                             turn: Integer(row.fetch("turn")), tool_call_id: row["tool_call_id"],
                             created_at: row.fetch("created_at"))
        end

        private

        # Creates the run's head on first use, then takes its row lock; returns the last seq.
        sig { params(run_id: String).returns(Integer) }
        def lock_head(run_id)
          ::Registry::StreamHead.insert({ "run_id" => run_id, "last_seq" => 0 }) # ON CONFLICT DO NOTHING
          Integer(::Registry::StreamHead.lock.where(run_id: run_id).pick(:last_seq))
        end

        # The events whose dedupe key the run does not have yet (nor an earlier event of the batch).
        sig { params(run_id: String, events: T::Array[NewStreamEvent]).returns(T::Array[NewStreamEvent]) }
        def unseen(run_id, events)
          keys = events.filter_map(&:dedupe_key)
          seen = keys.empty? ? [] : ::Registry::StreamEvent.where(run_id: run_id, dedupe_key: keys).pluck(:dedupe_key)
          events.select do |event|
            key = event.dedupe_key
            next true if key.nil?
            next false if seen.include?(key)

            seen << key
            true
          end
        end
      end
    end
  end
end

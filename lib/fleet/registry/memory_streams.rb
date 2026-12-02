# typed: strict
# frozen_string_literal: true

require "fleet/registry/streams"

module Fleet
  module Registry
    # Mutex-guarded run streams and findings for `MemoryStore` (tests, local runs).
    class MemoryStreams < Streams
      extend T::Sig

      sig { params(store: Store).void }
      def initialize(store:)
        super()
        @store = store
        @mutex = T.let(Mutex.new, Mutex)
        @events = T.let(Hash.new { |h, k| h[k] = [] }, T::Hash[String, T::Array[StreamEvent]])
        @keys = T.let(Hash.new { |h, k| h[k] = [] }, T::Hash[String, T::Array[String]])
        @findings = T.let(Hash.new { |h, k| h[k] = [] }, T::Hash[String, T::Array[FindingsRecord]])
      end

      sig { override.params(run_id: String, events: T::Array[NewStreamEvent], now_ms: Integer).returns(T::Array[StreamEvent]) }
      def append(run_id, events, now_ms:)
        @mutex.synchronize do
          log = T.must(@events[run_id])
          keys = T.must(@keys[run_id])
          events.filter_map do |event|
            key = event.dedupe_key
            next nil if key && keys.include?(key)

            keys << key if key
            row = StreamEvent.new(run_id: run_id, seq: (log.last&.seq || 0) + 1, kind: event.kind,
                                  attempt: event.attempt, payload: event.payload, created_at_ms: now_ms)
            log << row
            row
          end
        end
      end

      sig { override.params(run_id: String, after_seq: Integer, limit: Integer).returns(T::Array[StreamEvent]) }
      def after(run_id, after_seq:, limit:)
        @mutex.synchronize { @events.fetch(run_id, []).select { |e| e.seq > after_seq }.first(limit) }
      end

      sig { override.params(finished_before: String, limit: Integer).returns(Integer) }
      def prune(finished_before:, limit:)
        finished = @mutex.synchronize { @events.keys }.select do |run_id|
          at = @store.get_run(run_id)&.finished_at
          !at.nil? && at <= finished_before
        end
        @mutex.synchronize do
          finished.sum do |run_id|
            log = @events.fetch(run_id, [])
            removed = log.shift(limit).size
            limit -= removed
            forget(run_id) if log.empty?
            removed
          end
        end
      end

      sig do
        override.params(run_id: String, idempotency_key: String, findings: T::Hash[String, T.untyped], turn: Integer,
                        tool_call_id: T.nilable(String), created_at: String).returns(FindingsRecord)
      end
      def record_findings(run_id:, idempotency_key:, findings:, turn:, tool_call_id:, created_at:) # rubocop:disable Metrics/ParameterLists
        @mutex.synchronize do
          versions = T.must(@findings[run_id])
          existing = versions.find { |r| r.idempotency_key == idempotency_key }
          next existing if existing

          record = FindingsRecord.new(run_id: run_id, version: versions.size + 1, idempotency_key: idempotency_key,
                                      findings: findings, turn: turn, tool_call_id: tool_call_id,
                                      created_at: created_at)
          versions << record
          record
        end
      end

      sig { override.params(run_id: String).returns(T::Array[FindingsRecord]) }
      def findings(run_id)
        @mutex.synchronize { @findings.fetch(run_id, []).dup }
      end

      sig { override.params(run_ids: T::Array[String]).returns(T::Hash[String, FindingsRecord]) }
      def latest_findings(run_ids)
        @mutex.synchronize do
          run_ids.each_with_object({}) do |run_id, out|
            latest = @findings.fetch(run_id, []).last
            out[run_id] = latest if latest
          end
        end
      end

      private

      sig { params(run_id: String).void }
      def forget(run_id)
        @events.delete(run_id)
        @keys.delete(run_id)
      end
    end
  end
end

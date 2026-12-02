# typed: strict
# frozen_string_literal: true

require "logger"
require "sorbet-runtime"
require "fleet/siem/feed"
require "fleet/siem/filter"
require "fleet/siem/http_sink"
require "fleet/siem/job"

module Fleet
  module Siem
    # Streams the audit trail to the SIEM with at-least-once delivery (design §16). Each
    # pass claims the sink's cursor in the registry, reads the audit rows after it, sends
    # the ones the filter keeps as one batch, and moves the cursor past the batch only once
    # the sink has accepted it; a sink that is down leaves the cursor in place, so the same
    # records go again on a later pass, with a backoff, until it accepts them. Nothing is
    # lost and, in the normal case, nothing is sent twice: only a pass that delivered and
    # then failed to store its cursor repeats a batch (records carry their audit id for a
    # collector to deduplicate).
    #
    # Audit ids come from a sequence, so a transaction still open when a later one commits
    # leaves a gap the cursor must not jump: a pass stops before a gap until it has been
    # seen for `gap_grace_ms`, and only then treats it as permanent (a rolled-back insert,
    # an ON CONFLICT loser, a deleted row). Replicas of the control worker share the work
    # safely: the claim is a row lock that only one holds at a time.
    class Exporter
      extend T::Sig
      include Job

      Clock = T.type_alias { T.proc.returns(Integer) }
      MONOTONIC_MS = T.let(-> { T.cast(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond), Integer) },
                           Clock)

      sig { override.returns(String) }
      attr_reader :name

      sig do
        params(feed: Feed, sink: HttpSink, filter: Filter, name: String, batch_size: Integer, gap_grace_ms: Integer,
               from_latest: T::Boolean, clock_ms: Clock).void
      end
      def initialize(feed:, sink:, filter:, name: "default", batch_size: 200, gap_grace_ms: 10_000, # rubocop:disable Metrics/ParameterLists
                     from_latest: false, clock_ms: MONOTONIC_MS)
        @feed = feed
        @sink = sink
        @filter = filter
        @name = name
        @batch_size = batch_size
        @gap_grace_ms = gap_grace_ms
        @from_latest = from_latest
        @clock_ms = clock_ms
        # First time each missing id was seen, by id.
        @gaps = T.let({}, T::Hash[Integer, Integer])
      end

      # One pass. The number of records delivered, or nil when another exporter holds the
      # claim. Raises HttpSink::Error when the sink refused the batch (the cursor stays).
      sig { override.returns(T.nilable(Integer)) }
      def tick
        delivered = 0
        claimed = @feed.claim(@name, from_latest: @from_latest) do |last_id|
          ready = contiguous(@feed.entries_after(last_id, @batch_size), last_id)
          records = ready.filter_map { |entry| @filter.record(entry) }
          @sink.deliver(records) unless records.empty?
          delivered = records.size
          ready.empty? ? last_id : T.must(ready.last).id
        end
        claimed ? delivered : nil
      end

      private

      # The entries up to the first gap that is younger than the grace period.
      sig { params(entries: T::Array[Entry], last_id: Integer).returns(T::Array[Entry]) }
      def contiguous(entries, last_id)
        now = @clock_ms.call
        @gaps.delete_if { |id, _| id <= last_id }
        expected = last_id + 1
        stop = T.let(nil, T.nilable(Integer))
        entries.each_with_index do |entry, index|
          if entry.id != expected
            first_seen = (@gaps[expected] ||= now)
            stop ||= index if now - first_seen < @gap_grace_ms
          end
          expected = entry.id + 1
        end
        entries.first(stop || entries.size)
      end
    end
  end
end

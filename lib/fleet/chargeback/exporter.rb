# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/siem/job"
require "fleet/chargeback/feed"
require "fleet/chargeback/http_sink"

module Fleet
  module Chargeback
    # Pushes closed statements to the finance system, at least once and in id order
    # (design §13 "Chargeback"). Each statement goes in its own claim of the destination's
    # cursor: the cursor and the `chargeback.exported` audit event commit only after the
    # destination accepted it, so a destination that is down gets the same statement again
    # on a later pass, with the runner's backoff, and nothing after it jumps the queue. Only
    # a delivery whose commit then failed repeats; the statement's Idempotency-Key lets the
    # receiver drop that duplicate.
    class Exporter
      extend T::Sig
      include Siem::Job

      sig { override.returns(String) }
      attr_reader :name

      sig { params(feed: Feed, sink: HttpSink, name: String, batch_size: Integer).void }
      def initialize(feed:, sink:, name: "default", batch_size: 10)
        @feed = feed
        @sink = sink
        @name = name
        @batch_size = batch_size
      end

      # Up to `batch_size` statements. How many were delivered, or nil when another exporter
      # holds the claim. Raises HttpSink::Error when the destination refused one (statements
      # delivered before it in this pass stay delivered).
      sig { override.returns(T.nilable(Integer)) }
      def tick
        delivered = 0
        @batch_size.times do
          sent = T.let(false, T::Boolean)
          claimed = @feed.claim(@name) do |last_id|
            entry = @feed.statement_after(last_id)
            next last_id if entry.nil?

            @sink.deliver(entry)
            @feed.exported(entry, @name)
            sent = true
            entry.id
          end
          return nil if !claimed && delivered.zero?
          break unless sent

          delivered += 1
        end
        delivered
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "logger"
require "fleet/registry/streams"
require "fleet/brain/stream_listener"

module Fleet
  module Brain
    # Writes one model call's live output to the run's stream (design §17): a
    # `turn_started` per provider try, the text the model writes in batches (`text_delta`,
    # flushed once FLUSH_CHARS are pending or FLUSH_MS after the oldest pending text, so a
    # fast model costs a few inserts a second, not one per token), `turn_completed` once the
    # message is in the transcript, and `attempt_abandoned` for output the UI must discard.
    #
    # Every brain event carries an attempt id `<workflow run id>:<activity id>:<n>.<try>`:
    # n is Temporal's activity attempt, try counts provider calls within it (router
    # fallbacks, the no-temperature retry). A new try abandons the previous one; a new
    # Temporal attempt abandons the whole previous attempt, which is how a brain that died
    # mid-stream is cleaned up by its retry. The transcript, not the
    # stream, is the record: turn_completed carries the final text so a client that missed
    # deltas (a failed write is logged and dropped) still shows the right message.
    #
    # Thread-safe: the activity thread feeds deltas while a Ticker flushes on time.
    class StreamWriter
      extend T::Sig
      include StreamListener

      Kind = Registry::StreamKind
      ClockMs = T.type_alias { T.proc.returns(Integer) }

      FLUSH_CHARS = 512
      FLUSH_MS = 150
      # turn_completed carries the final text up to this many characters (the transcript has all of it).
      MAX_FINAL_TEXT = 65_536

      MONOTONIC_MS = T.let(-> { Integer(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)) }, ClockMs)
      WALL_MS = T.let(-> { Integer(Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)) }, ClockMs)

      sig { returns(String) }
      attr_reader :attempt

      # `attempt` is `<workflow run id>:<activity id>:<n>`; `previous` the attempt before it, if any.
      sig do
        params(streams: Registry::Streams, run_id: String, turn: Integer, attempt: String,
               previous: T.nilable(String), logger: Logger, clock_ms: ClockMs, wall_ms: ClockMs).void
      end
      def initialize(streams:, run_id:, turn:, attempt:, previous: nil, logger: Logger.new(IO::NULL), # rubocop:disable Metrics/ParameterLists
                     clock_ms: MONOTONIC_MS, wall_ms: WALL_MS)
        @streams = streams
        @run_id = run_id
        @turn = turn
        @attempt = attempt
        @previous = previous
        @logger = logger
        @clock_ms = clock_ms
        @wall_ms = wall_ms
        @mutex = T.let(Mutex.new, Mutex)
        @try = T.let(0, Integer)
        @pending = T.let(+"", String)
        @pending_since = T.let(nil, T.nilable(Integer))
      end

      # The attempt id of the current try.
      sig { returns(String) }
      def try_id = "#{@attempt}.#{@try}"

      # Discards what the previous Temporal attempt streamed (its worker may have died mid-call).
      sig { void }
      def open
        previous = @previous
        write([event(Kind::ATTEMPT_ABANDONED, { "attempt" => previous, "reason" => "retried" }, previous)]) if previous
      end

      # A provider call begins: abandons the previous try of this attempt, if any.
      sig { override.params(provider: String, model: String).void }
      def start(provider:, model:)
        @mutex.synchronize do
          flush_locked
          if @try.positive?
            write([event(Kind::ATTEMPT_ABANDONED, { "attempt" => try_id, "reason" => "superseded" }, try_id)])
          end
          @try += 1
          write([event(Kind::TURN_STARTED, { "turn" => @turn, "provider" => provider, "model" => model }, try_id)])
        end
      end

      sig { override.params(text: String).void }
      def delta(text)
        return if text.empty?

        @mutex.synchronize do
          @pending << text
          @pending_since ||= @clock_ms.call
          flush_locked if @pending.length >= FLUSH_CHARS || due?
        end
      end

      # Flushes pending text that has waited FLUSH_MS (the Ticker calls this).
      sig { void }
      def tick
        @mutex.synchronize { flush_locked if due? }
      end

      sig { params(payload: T::Hash[String, T.untyped]).void }
      def completed(payload)
        @mutex.synchronize do
          flush_locked
          text = payload.fetch("text", "").to_s
          final = payload.merge("turn" => @turn, "text" => text[0, MAX_FINAL_TEXT],
                                "truncated" => text.length > MAX_FINAL_TEXT)
          write([event(Kind::TURN_COMPLETED, final, try_id)])
        end
      end

      # The call failed: what this attempt streamed will not be completed by it.
      sig { params(reason: String).void }
      def abandon(reason)
        @mutex.synchronize do
          @pending = +""
          @pending_since = nil
          write([event(Kind::ATTEMPT_ABANDONED, { "attempt" => @attempt, "reason" => reason }, try_id)])
        end
      end

      private

      sig { returns(T::Boolean) }
      def due?
        since = @pending_since
        !since.nil? && @clock_ms.call - since >= FLUSH_MS
      end

      sig { void }
      def flush_locked
        return if @pending.empty?

        text = @pending
        @pending = +""
        @pending_since = nil
        write([event(Kind::TEXT_DELTA, { "text" => text }, try_id)])
      end

      sig { params(kind: String, payload: T::Hash[String, T.untyped], attempt: String).returns(Registry::NewStreamEvent) }
      def event(kind, payload, attempt)
        Registry::NewStreamEvent.new(kind: kind, payload: payload, attempt: attempt)
      end

      # Best effort: the stream is for liveness, so a failed write is logged, not raised.
      sig { params(events: T::Array[Registry::NewStreamEvent]).void }
      def write(events)
        @streams.append(@run_id, events, now_ms: @wall_ms.call)
      rescue StandardError => e
        @logger.warn("run #{@run_id}: stream write failed (#{e.class}: #{e.message}); continuing")
      end
    end

    # Calls `tick` every `interval_ms` and `heartbeat` every `heartbeat_ms` on its own thread
    # until stopped: flushes a writer's pending text while the model pauses, and heartbeats
    # the activity while the provider call is in flight, so a brain that dies mid-call is
    # noticed after the heartbeat timeout instead of the five-minute start-to-close.
    class Ticker
      extend T::Sig

      sig do
        params(interval_ms: Integer, heartbeat_ms: Integer, tick: T.proc.void, heartbeat: T.proc.void).void
      end
      def initialize(interval_ms:, heartbeat_ms:, tick:, heartbeat:)
        @interval_ms = interval_ms
        @heartbeat_every = T.let([heartbeat_ms / interval_ms, 1].max, Integer)
        @tick = tick
        @heartbeat = heartbeat
        @mutex = T.let(Mutex.new, Mutex)
        @stopped = T.let(ConditionVariable.new, ConditionVariable)
        @stop = T.let(false, T::Boolean)
        @thread = T.let(nil, T.nilable(Thread))
      end

      sig { returns(Ticker) }
      def start
        @thread = Thread.new { run }
        self
      end

      sig { void }
      def stop
        @mutex.synchronize do
          @stop = true
          @stopped.signal
        end
        @thread&.join
      end

      private

      sig { void }
      def run
        count = 0
        loop do
          @mutex.synchronize { @stopped.wait(@mutex, Rational(@interval_ms, 1000)) unless @stop }
          break if @mutex.synchronize { @stop }

          count += 1
          @tick.call
          @heartbeat.call if (count % @heartbeat_every).zero?
        rescue StandardError
          nil # a failed tick or heartbeat must never kill the call it watches
        end
      end
    end
  end
end

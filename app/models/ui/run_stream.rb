# typed: strict
# frozen_string_literal: true

module Ui
  # The server side of the run page's live view (design §17): Server-Sent Events read from
  # the run's stream log (`Fleet::Registry::Streams`) by polling `seq > cursor`, never by
  # LISTEN/NOTIFY, so nothing is lost when the brain, the Rails server or the browser
  # restarts: every frame carries `id: <seq>`, the browser's EventSource sends the last one
  # back as `Last-Event-ID` when it reconnects, and the replay starts right after it.
  #
  # Consecutive text deltas of one model attempt are sent as one frame whose id is the last
  # of their seqs (a reconnect still resumes exactly after it). Each poll borrows a
  # database connection only for its query (`with_connection`), so an idle stream holds
  # none. The stream ends with an `end` event once the run is terminal and everything is
  # sent; it also ends after `max_ms` (the browser reconnects, so a Puma thread is never
  # held indefinitely), and writes a keepalive comment every `keepalive_ms` so a client
  # that went away is noticed.
  class RunStream
    extend T::Sig

    Kind = Fleet::Registry::StreamKind
    Write = T.type_alias { T.proc.params(chunk: String).void }

    POLL_MS = 250
    KEEPALIVE_MS = 5_000
    MAX_MS = 300_000
    BATCH = 500
    RETRY_MS = 1_000
    # Payloads that carry tool arguments or output pass through Fleet::Redaction.
    SCRUBBED = T.let([Kind::TOOL_CALL_STARTED, Kind::TOOL_RESULT, Kind::TURN_COMPLETED].freeze, T::Array[String])

    # Process-wide cap on open streams (FLEET_UI_MAX_STREAMS): each one holds a Puma
    # thread for as long as it is open, so the default leaves one thread of the pool
    # (RAILS_MAX_THREADS) for ordinary pages.
    class Slots
      extend T::Sig

      sig { params(max: Integer).void }
      def initialize(max)
        @max = max
        @open = T.let(0, Integer)
        @mutex = T.let(Mutex.new, Mutex)
      end

      sig { returns(Integer) }
      attr_reader :max

      sig { returns(T::Boolean) }
      def acquire
        @mutex.synchronize do
          next false if @open >= @max

          @open += 1
          true
        end
      end

      sig { void }
      def release
        @mutex.synchronize { @open -= 1 if @open.positive? }
      end

      sig { params(env: T::Hash[String, T.nilable(String)]).returns(Integer) }
      def self.max_from(env)
        explicit = env["FLEET_UI_MAX_STREAMS"].to_s
        return [Integer(explicit, 10), 1].max unless explicit.empty?

        [Integer(env.fetch("RAILS_MAX_THREADS", nil) || "3", 10) - 1, 1].max
      end
    end

    @slots = T.let(nil, T.nilable(Slots))

    class << self
      extend T::Sig

      sig { returns(Slots) }
      def slots
        @slots ||= Slots.new(Slots.max_from(ENV.to_h))
      end

      sig { params(slots: T.nilable(Slots)).void }
      attr_writer :slots

      # A Last-Event-ID (or `after` parameter) as a seq; anything else starts from the beginning.
      sig { params(value: T.untyped).returns(Integer) }
      def cursor(value)
        text = value.to_s.strip
        text.match?(/\A\d{1,18}\z/) ? Integer(text, 10) : 0
      end
    end

    sig do
      params(store: Fleet::Registry::Store, run_id: String, after: Integer, poll_ms: Integer, keepalive_ms: Integer,
             max_ms: Integer, clock: T.proc.returns(Integer), sleeper: T.proc.params(ms: Integer).void).void
    end
    def initialize(store:, run_id:, after:, poll_ms: POLL_MS, keepalive_ms: KEEPALIVE_MS, max_ms: MAX_MS, # rubocop:disable Metrics/ParameterLists
                   clock: -> { Integer(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)) },
                   sleeper: ->(ms) { sleep(Rational(ms, 1000)) })
      @store = store
      @run_id = run_id
      @cursor = after
      @poll_ms = poll_ms
      @keepalive_ms = keepalive_ms
      @max_ms = max_ms
      @clock = clock
      @sleeper = sleeper
    end

    # Writes frames until the run is over and drained, or `max_ms` passes.
    sig { params(write: Write).void }
    def run(&write)
      write.call("retry: #{RETRY_MS}\n\n")
      started = @clock.call
      last_write = started
      loop do
        if sent_new?(write)
          last_write = @clock.call
          next
        end
        return finish(write) if terminal?
        return if @clock.call - started >= @max_ms

        if @clock.call - last_write >= @keepalive_ms
          write.call(": keepalive\n\n")
          last_write = @clock.call
        end
        @sleeper.call(@poll_ms)
      end
    end

    # The SSE frames for a batch of events (exposed for specs and the view).
    sig { params(events: T::Array[Fleet::Registry::StreamEvent]).returns(T::Array[String]) }
    def self.frames(events)
      merged = T.let([], T::Array[Fleet::Registry::StreamEvent])
      events.each do |event|
        last = merged.last
        if last && last.kind == Kind::TEXT_DELTA && event.kind == Kind::TEXT_DELTA && last.attempt == event.attempt
          text = "#{last.payload['text']}#{event.payload['text']}"
          merged[-1] = Fleet::Registry::StreamEvent.new(run_id: event.run_id, seq: event.seq, kind: event.kind,
                                                        attempt: event.attempt, payload: { "text" => text },
                                                        created_at_ms: event.created_at_ms)
        else
          merged << event
        end
      end
      merged.map { |event| frame(event) }
    end

    sig { params(event: Fleet::Registry::StreamEvent).returns(String) }
    def self.frame(event)
      payload = SCRUBBED.include?(event.kind) ? Fleet::Redaction.scrub(event.payload) : event.payload
      data = { "seq" => event.seq, "kind" => event.kind, "attempt" => event.attempt, "at" => event.created_at_ms,
               "payload" => payload }
      "id: #{event.seq}\ndata: #{JSON.generate(data)}\n\n"
    end

    private

    # Sends what is new; true when there was something.
    sig { params(write: Write).returns(T::Boolean) }
    def sent_new?(write)
      events = borrow { @store.streams.after(@run_id, after_seq: @cursor, limit: BATCH) }
      return false if events.empty?

      self.class.frames(events).each { |chunk| write.call(chunk) }
      @cursor = T.must(events.last).seq
      true
    end

    # Its status event is written before the terminal status (RegistryUpdateRun), so once
    # the row says terminal one more drain sends the rest.
    sig { returns(T::Boolean) }
    def terminal?
      status = borrow { @store.get_run(@run_id)&.status }
      status.nil? || ::Registry::Queries::ACTIVE_STATUSES.exclude?(status) # a vanished run ends too
    end

    sig { params(write: Write).void }
    def finish(write)
      nil while sent_new?(write)
      write.call("event: end\ndata: {\"seq\":#{@cursor}}\n\n")
    end

    sig do
      type_parameters(:R).params(blk: T.proc.returns(T.type_parameter(:R))).returns(T.type_parameter(:R))
    end
    def borrow(&blk)
      ActiveRecord::Base.connection_pool.with_connection { blk.call }
    end
  end
end

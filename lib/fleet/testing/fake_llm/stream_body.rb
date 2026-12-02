# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/testing/fake_llm/stream_renderer"

module Fleet
  module Testing
    module FakeLLM
      # Raised out of a stream whose pause gate stayed shut: the server drops the connection
      # without finishing the chunked body, so the client sees a cut-off response. It is a
      # connection reset so WEBrick closes the socket and logs it at debug level only.
      class StreamCut < Errno::ECONNRESET; end

      # A Rack streaming body (it responds to `call`, not `each`), which rackup's WEBrick
      # handler hands to WEBrick as a body proc: each frame reaches the socket when it is
      # written, through WEBrick's chunked encoder. Frames go out `delay_ms` apart; at the
      # pause point it waits for the gate. A client that hangs up ends it quietly.
      class StreamBody
        extend T::Sig

        Gate = T.type_alias { T.proc.params(name: String).returns(T::Boolean) }
        Sleeper = T.type_alias { T.proc.params(ms: Integer).void }

        DISCONNECTED = T.let([Errno::EPIPE, Errno::ECONNRESET, IOError].freeze, T::Array[T.class_of(Exception)])
        SLEEP = T.let(->(ms) { sleep(Rational(ms, 1000)) }, Sleeper)

        sig { returns(Stream) }
        attr_reader :stream

        # The Rack response for `stream`: chunked, so WEBrick sends each frame as it is written
        # and a cut stream has no final chunk.
        sig { params(stream: Stream, gate: Gate).returns([Integer, T::Hash[String, String], StreamBody]) }
        def self.rack(stream, gate:)
          [200, { "content-type" => stream.content_type, "cache-control" => "no-cache",
                  "transfer-encoding" => "chunked" }, new(stream, gate: gate)]
        end

        # `gate` waits for a gate by name and says whether it opened in time.
        sig { params(stream: Stream, gate: Gate, sleeper: Sleeper).void }
        def initialize(stream, gate:, sleeper: SLEEP)
          @stream = stream
          @gate = gate
          @sleeper = sleeper
        end

        # Writes the frames to `out` (WEBrick's chunked writer, or any IO).
        sig { params(out: T.untyped).void }
        def call(out)
          delay = @stream.options.delay_ms
          @stream.frames.each_with_index do |frame, i|
            pause if i == @stream.pause_at
            @sleeper.call(delay) if i.positive? && delay.positive?
            break unless write(out, frame)
          end
        end

        private

        sig { void }
        def pause
          name = T.must(@stream.options.pause_gate)
          raise StreamCut, "fake-llm: stream gate #{name.inspect} was not released in time" unless @gate.call(name)
        end

        sig { params(out: T.untyped, frame: String).returns(T::Boolean) }
        def write(out, frame)
          out.write(frame)
          true
        rescue *DISCONNECTED
          false
        end
      end
    end
  end
end

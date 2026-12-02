# typed: strict
# frozen_string_literal: true

require "json"
require "zlib"
require "sorbet-runtime"

module Fleet
  module Testing
    module FakeLLM
      # Encodes AWS event-stream messages (`application/vnd.amazon.eventstream`), the framing
      # Bedrock ConverseStream answers in. Pure Ruby and zlib, since the fake LLM's image has
      # no AWS gems:
      #
      #   total length (uint32 BE) | headers length (uint32 BE) | prelude CRC32
      #   headers | payload | message CRC32
      #
      # Each header is name length (uint8), name, value type (7, a string), value length
      # (uint16 BE), value.
      module EventStream
        extend T::Sig

        STRING = 7
        PRELUDE_BYTES = 12
        CRC_BYTES = 4

        # One `event` message whose payload is `payload` as JSON.
        sig { params(event_type: String, payload: T::Hash[String, T.untyped]).returns(String) }
        def self.encode(event_type, payload)
          headers = header(":event-type", event_type) + header(":content-type", "application/json") +
                    header(":message-type", "event")
          body = JSON.generate(payload).b
          prelude = [PRELUDE_BYTES + headers.bytesize + body.bytesize + CRC_BYTES, headers.bytesize].pack("NN")
          message = prelude + [Zlib.crc32(prelude)].pack("N") + headers + body
          message + [Zlib.crc32(message)].pack("N")
        end

        sig { params(name: String, value: String).returns(String) }
        def self.header(name, value)
          [name.bytesize, name, STRING, value.bytesize, value].pack("Ca*Cna*")
        end
      end
    end
  end
end

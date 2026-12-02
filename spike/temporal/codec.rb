# typed: false
# frozen_string_literal: true

require "zlib"
require "temporalio/converters"
require "temporalio/api"

module Spike
  # Stand-in for the Vault-transit-backed codec: wraps every payload so nothing readable
  # lands in history. Encryption here is deflate + a marker; the shape is what matters.
  class WrapCodec < Temporalio::Converters::PayloadCodec
    ENCODING = "binary/fleet-spike-wrapped"

    def encode(payloads)
      payloads.map do |p|
        Temporalio::Api::Common::V1::Payload.new(
          metadata: { "encoding" => ENCODING },
          data: Zlib::Deflate.deflate(p.to_proto)
        )
      end
    end

    def decode(payloads)
      payloads.map do |p|
        next p unless p.metadata["encoding"] == ENCODING

        Temporalio::Api::Common::V1::Payload.decode(Zlib::Inflate.inflate(p.data))
      end
    end
  end
end

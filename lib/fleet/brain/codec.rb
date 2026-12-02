# typed: strict
# frozen_string_literal: true

require "temporalio/converters"

module Fleet
  module Brain
    # Placeholder for the Vault-transit payload codec (design §8.3, §16). It passes payloads
    # through unchanged, but wiring it in forces the worker to run with
    # `workflow_payload_codec_thread_pool`, so swapping in encryption later is a one-line
    # change rather than a worker reconfiguration.
    class Codec < Temporalio::Converters::PayloadCodec
      extend T::Sig

      sig { params(payloads: T::Enumerable[T.untyped]).returns(T::Array[T.untyped]) }
      def encode(payloads)
        payloads.to_a
      end

      sig { params(payloads: T::Enumerable[T.untyped]).returns(T::Array[T.untyped]) }
      def decode(payloads)
        payloads.to_a
      end
    end
  end
end

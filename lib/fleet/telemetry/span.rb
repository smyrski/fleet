# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/telemetry/attributes"

module Fleet
  module Telemetry
    # The span a Telemetry block receives: attributes set through it are cleaned
    # (Telemetry::Attributes). NONE stands in while tracing is off, so instrumented code
    # never checks.
    class Span
      extend T::Sig

      sig { params(otel: T.untyped).void }
      def initialize(otel)
        @otel = otel
      end

      sig { returns(T::Boolean) }
      def recording? = !@otel.nil?

      sig { params(attributes: Attributes::Map).returns(Span) }
      def set(attributes)
        @otel&.add_attributes(Attributes.clean(attributes))
        self
      end

      # Marks the span failed without an exception (a tool denied, a call that timed out).
      sig { params(message: String).returns(Span) }
      def error(message)
        @otel&.status = ::OpenTelemetry::Trace::Status.error(Attributes.string(message))
        self
      end

      NONE = T.let(new(nil), Span)
    end
  end
end

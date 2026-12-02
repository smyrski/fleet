# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Siem
    # What Siem::Runner drives: an exporter that works in passes. The SIEM exporter and the
    # chargeback push exporter (Chargeback::Exporter) are both one.
    module Job
      extend T::Sig
      extend T::Helpers

      interface!

      # The destination's name, for the log.
      sig { abstract.returns(String) }
      def name; end

      # One pass: how many records it delivered, or nil when another exporter holds the
      # destination's claim. Raises when a delivery failed.
      sig { abstract.returns(T.nilable(Integer)) }
      def tick; end
    end
  end
end

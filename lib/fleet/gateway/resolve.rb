# typed: strict
# frozen_string_literal: true

module Fleet
  module Gateway
    # The `on_resolve` trigger option (design §5): `signal` (the default) delivers a resolved
    # alert to the running workflow as `trigger_update`; `ignore` acknowledges and drops it.
    module Resolve
      extend T::Sig

      # True unless the agent declares triggers for `source` and every one of them sets
      # `on_resolve: ignore`. `triggers` is the version's verbatim `spec.triggers`.
      sig { params(triggers: T::Array[T::Hash[String, T.untyped]], source: String).returns(T::Boolean) }
      def self.signal?(triggers, source)
        relevant = triggers.select { |t| t["type"] == source }
        relevant.empty? || relevant.any? { |t| t.fetch("on_resolve", "signal") != "ignore" }
      end

      # The audit reason recorded for a resolve notification.
      sig { params(wanted: T::Boolean, delivered: T::Boolean, workflow_id: String).returns(String) }
      def self.reason(wanted:, delivered:, workflow_id:)
        return "on_resolve is ignore" unless wanted

        delivered ? "signaled trigger_update" : "no running workflow for #{workflow_id}"
      end
    end
  end
end

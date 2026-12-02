# typed: strict
# frozen_string_literal: true

require "opentelemetry"
require "temporalio/client/interceptor"
require "temporalio/worker/interceptor"
require "fleet/telemetry/attributes"

module Fleet
  module Telemetry
    # Temporal activity interceptor that tags the activity's span (the TracingInterceptor's
    # `RunActivity:<name>`, current when this runs inside it) with the run id from the
    # activity's input, so control's Vault and sandbox spans join the run by id as well as
    # by trace (design §17). Every Fleet activity takes one hash, most with a `run_id`.
    class ActivityTags
      extend T::Sig
      # Client interceptors are handed to workers by the client, so this is one too (a no-op).
      include Temporalio::Client::Interceptor
      include Temporalio::Worker::Interceptor::Activity

      # @!visibility private
      class Inbound < Temporalio::Worker::Interceptor::Activity::Inbound
        extend T::Sig

        sig { params(input: Temporalio::Worker::Interceptor::Activity::ExecuteInput).returns(T.untyped) }
        def execute(input)
          payload = input.args.first
          run_id = payload.is_a?(::Hash) ? payload["run_id"] : nil
          if run_id.is_a?(String)
            ::OpenTelemetry::Trace.current_span.add_attributes(Attributes.clean({ "fleet.run_id" => run_id }))
          end
          super
        end
      end

      sig do
        params(next_interceptor: Temporalio::Worker::Interceptor::Activity::Inbound)
          .returns(Temporalio::Worker::Interceptor::Activity::Inbound)
      end
      def intercept_activity(next_interceptor)
        Inbound.new(next_interceptor)
      end
    end
  end
end

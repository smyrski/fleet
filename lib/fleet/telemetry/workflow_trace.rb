# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "temporalio/workflow"
require "fleet/telemetry/attributes"

module Fleet
  module Telemetry
    # Spans of a run's own workflow code (design §17: a span per turn), made with the
    # Temporal TracingInterceptor's tracer and timed with workflow time, so they have real
    # durations: `fleet.turn` from the turn's model call until the next turn starts (its
    # tool calls' activity spans are children), and `fleet.wait` for each approval, human
    # or pause wait. Like the interceptor's own workflow spans they are made only when not
    # replaying and only under a traced start; a worker that replays a run mid-turn loses
    # that turn's span (its activities then hang off the workflow span). Without the
    # interceptor every method is a no-op that never touches OpenTelemetry.
    class WorkflowTrace
      extend T::Sig

      # Where Temporalio::Contrib::OpenTelemetry::TracingInterceptor keeps itself.
      ROOT_KEY = :__temporal_opentelemetry_tracing_interceptor

      # An open span and the context token that made it current.
      class Open
        extend T::Sig

        sig { returns(T.untyped) }
        attr_reader :span, :token

        sig { params(span: T.untyped, token: T.untyped).void }
        def initialize(span, token)
          @span = span
          @token = token
        end
      end

      sig { params(run_id: String).void }
      def initialize(run_id)
        @run_id = run_id
        @turn = T.let(nil, T.nilable(Open))
      end

      # Called before each command: a model call starts turn `turn` (and ends the last one).
      sig { params(model_call: T::Boolean, turn: Integer).void }
      def step(model_call:, turn:)
        return unless model_call

        close
        @turn = start("fleet.turn", { "fleet.turn" => turn })
      end

      # Ends the open turn span (the run finished or continues as new).
      sig { void }
      def close
        finish(@turn, {})
        @turn = nil
      end

      # Runs a wait (the block answers whether it timed out) in a `fleet.wait` span.
      sig { params(reason: String, blk: T.proc.returns(T::Boolean)).returns(T::Boolean) }
      def waiting(reason, &blk)
        open = start("fleet.wait", { "fleet.wait.reason" => reason })
        timed_out = T.let(false, T::Boolean)
        begin
          timed_out = blk.call
        ensure
          finish(open, { "fleet.wait.timed_out" => timed_out })
        end
      end

      private

      sig { params(name: String, attributes: Attributes::Map).returns(T.nilable(Open)) }
      def start(name, attributes)
        root = T.let(Temporalio::Workflow.storage[ROOT_KEY], T.untyped)
        return nil if root.nil? || Temporalio::Workflow::Unsafe.replaying?

        time = Temporalio::Workflow.now
        # OpenTelemetry uses mutexes, random ids and the clock: none of it is workflow code.
        Temporalio::Workflow::Unsafe.durable_scheduler_disabled do
          next nil unless ::OpenTelemetry::Trace.current_span.context.valid?

          span = root.tracer.start_span(name, attributes: Attributes.clean(attributes.merge("fleet.run_id" => @run_id)),
                                              start_timestamp: time, kind: :internal)
          Open.new(span, ::OpenTelemetry::Context.attach(::OpenTelemetry::Trace.context_with_span(span)))
        end
      end

      sig { params(open: T.nilable(Open), attributes: Attributes::Map).void }
      def finish(open, attributes)
        return if open.nil?

        time = Temporalio::Workflow.now
        Temporalio::Workflow::Unsafe.durable_scheduler_disabled do
          open.span.add_attributes(Attributes.clean(attributes))
          ::OpenTelemetry::Context.detach(open.token)
          open.span.finish(end_timestamp: time)
        end
      end
    end
  end
end

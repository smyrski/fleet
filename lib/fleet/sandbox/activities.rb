# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "temporalio/activity"
require "fleet/contracts"
require "fleet/sandbox/appa/client"
require "fleet/sandbox/builtin_hooks"
require "fleet/sandbox/invoke"
require "fleet/sandbox/outputs"
require "fleet/telemetry/gen_ai"
require "fleet/workflows/subagent_payloads"

module Fleet
  module Sandbox
    # Temporal activity definitions served on the run's own task queue (design §8.4, §8.5).
    # Payloads are plain string-keyed hashes of the contracts in lib/fleet/contracts.rb.
    module Activities
      # `tool.invoke`: ToolInvokeInput hash in, ToolInvokeOutput hash out. Heartbeats while a
      # tool runs and polls cancellation instead of raising, so a canceled activity can kill
      # the tool's process group and write its markers before returning.
      class ToolInvoke < Temporalio::Activity::Definition
        extend T::Sig

        activity_name "tool.invoke"
        activity_cancel_raise false

        sig { params(invoke: Invoke).void }
        def initialize(invoke)
          super()
          @invoke = invoke
        end

        sig { params(input: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(input)
          context = Temporalio::Activity::Context.current
          parsed = Fleet::Contracts::ToolInvokeInput.from_hash(input)
          Telemetry::GenAi.execute_tool(parsed) do |span|
            output = @invoke.call(parsed, heartbeat: -> { context.heartbeat },
                                          canceled: -> { context.cancellation.canceled? })
            Telemetry::GenAi.tool_result(span, output)
            output.to_h
          end
        end
      end

      # `tool.turn_end`: { "run_id", "turn" } in. Tells the OpenAPPA runtime that a Fleet turn
      # is over (the model's tool calls of that turn have all been answered), which closes
      # any call it allowed but never saw a result for (Appa::Client#turn_end).
      class TurnEnd < Temporalio::Activity::Definition
        extend T::Sig

        activity_name "tool.turn_end"

        sig { params(appa: Appa::Client).void }
        def initialize(appa)
          super()
          @appa = appa
        end

        sig { params(input: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(input)
          @appa.turn_end
          { "run_id" => input["run_id"], "turn" => input["turn"] }
        end
      end

      # `tool.builtin_call`: ToolInvokeInput hash in (a builtin the workflow runs itself),
      # ToolInvokeOutput hash out: ok when OpenAPPA allows the call, denied otherwise.
      class BuiltinCall < Temporalio::Activity::Definition
        extend T::Sig

        activity_name "tool.builtin_call"

        sig { params(hooks: BuiltinHooks).void }
        def initialize(hooks)
          super()
          @hooks = hooks
        end

        sig { params(input: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(input)
          @hooks.call(Fleet::Contracts::ToolInvokeInput.from_hash(input)).to_h
        end
      end

      # `tool.builtin_result`: BuiltinResultInput hash in, ToolInvokeOutput hash out: the
      # builtin's content as OpenAPPA lets the model read it.
      class BuiltinResult < Temporalio::Activity::Definition
        extend T::Sig

        activity_name "tool.builtin_result"

        sig { params(hooks: BuiltinHooks).void }
        def initialize(hooks)
          super()
          @hooks = hooks
        end

        sig { params(input: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(input)
          parsed = Fleet::Workflows::Payloads::BuiltinResultInput.from_hash(input)
          @hooks.result(parsed.invoke, parsed.content).to_h
        end
      end

      # `tool.read_more`: { "ref", "offset", "limit" } in, a slice of a kept output out.
      class ToolReadMore < Temporalio::Activity::Definition
        extend T::Sig

        activity_name "tool.read_more"

        DEFAULT_LIMIT = 32_768

        sig { params(outputs: Outputs).void }
        def initialize(outputs)
          super()
          @outputs = outputs
        end

        sig { params(input: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(input)
          @outputs.read_more(input.fetch("ref").to_s, input.fetch("offset", 0).to_i,
                             input.fetch("limit", DEFAULT_LIMIT).to_i).to_h
        end
      end
    end
  end
end

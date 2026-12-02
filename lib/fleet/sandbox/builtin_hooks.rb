# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/sandbox/appa/client"

module Fleet
  module Sandbox
    # OpenAPPA hook events for the builtins the workflow runs itself (`spawn_subagent`,
    # `await_subagents`; design §12, §9.6): the sandbox owns the run's runtime session, so
    # the workflow asks it to report such a call before it runs (`tool_call`, raw spelling
    # `builtin:<name>`) and its content before the model reads it (`tool_result`). Observe
    # mode and fail-closed behavior are the hook client's, as for every other tool.
    class BuiltinHooks
      extend T::Sig

      Status = Contracts::ToolStatus

      sig { params(appa: Appa::Client).void }
      def initialize(appa)
        @appa = appa
      end

      # Allowed: ok with the runtime's decision and no content. Denied: the reason (with any
      # remedy offers) as content, as a denied tool call reads.
      sig { params(input: Contracts::ToolInvokeInput).returns(Contracts::ToolInvokeOutput) }
      def call(input)
        decision = @appa.tool_call(input.call, input.tool).to_policy_decision
        status = decision.action == "allow" ? Status::OK : Status::DENIED
        content = status == Status::OK ? "" : decision.reason
        Contracts::ToolInvokeOutput.new(status: status, content: content, decision: decision)
      end

      # The content as the model may read it: unchanged, a sanitizer's rewrite, or denied
      # when the runtime blocks it.
      sig do
        params(invoke: Contracts::ToolInvokeInput, content: String).returns(Contracts::ToolInvokeOutput)
      end
      def result(invoke, content)
        output = Contracts::ToolInvokeOutput.new(status: Status::OK, content: content, total_bytes: content.bytesize)
        @appa.tool_result(invoke.call, invoke.tool, output)
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "logger"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/sandbox/appa/client"
require "fleet/sandbox/appa/relay"

module Fleet
  module Sandbox
    module Appa
      # Runs an `execute_remedy_plan` offer on the runtime while holding the authority relay
      # (when the plan binds an authority). A consult the gateway answered pending leaves the
      # runtime's no-answer text as the content and turns the result into AWAITING_APPROVAL
      # for that approval, for the workflow to wait on. Relay::Busy is the caller's to handle.
      class RemedyRun
        extend T::Sig

        sig { params(client: Client, relay: T.nilable(Relay), logger: Logger).void }
        def initialize(client:, relay:, logger:)
          @client = client
          @relay = relay
          @logger = logger
        end

        sig { params(input: Contracts::ToolInvokeInput).returns(Contracts::ToolInvokeOutput) }
        def call(input)
          tool = input.tool
          relay = @relay
          run = -> { @client.execute_remedy(input.call, tool, timeout: tool.timeout_seconds) }
          return run.call if relay.nil?

          output = relay.hold(wait_ms: tool.timeout_seconds * 1000, &run)
          pending = relay.pending
          return output if pending.nil?

          @logger.info("appa remedy #{input.call.id} awaits approval #{pending}")
          Contracts::ToolInvokeOutput.from_hash(output.to_h.merge("status" => Contracts::ToolStatus::AWAITING_APPROVAL,
                                                                  "approval_id" => pending))
        end
      end
    end
  end
end

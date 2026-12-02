# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/workflows/activity_catalog"
require "fleet/workflows/payloads"
require "fleet/workflows/state"

module Fleet
  module Workflows
    # The workflow's ensure path: writes tool-call records still buffered, records a terminal
    # status if none was recorded, and stops a sandbox that is still up. Every step is
    # best-effort so one failure does not hide the other. Side effects go through `call` so
    # the logic stays pure and testable.
    module Cleanup
      extend T::Sig

      Call = T.type_alias { T.proc.params(name: String, payload: T::Hash[String, T.untyped]).void }
      Log = T.type_alias { T.proc.params(message: String).void }

      sig { params(run_id: String, state: State, canceled: T::Boolean, call: Call, log: Log).void }
      def self.run(run_id:, state:, canceled:, call:, log:)
        unless state.call_records.empty?
          records = Payloads::RecordToolCallsInput.new(run_id: run_id, calls: state.call_records)
          safely(log) { call.call(ActivityCatalog::REGISTRY_RECORD_TOOL_CALLS, records.to_h) }
        end
        unless [Phase::STOP_SANDBOX, Phase::DONE].include?(state.phase)
          status = canceled ? Contracts::RunStatus::CANCELED : Contracts::RunStatus::FAILED
          update = Payloads::UpdateRunInput.new(run_id: run_id, changes: { "status" => status })
          safely(log) { call.call(ActivityCatalog::REGISTRY_UPDATE_RUN, update.to_h) }
        end
        sandbox = state.sandbox
        return if sandbox.nil? || state.phase == Phase::DONE

        stop = Contracts::SandboxStopInput.new(run_id: run_id, sandbox_id: sandbox.sandbox_id,
                                               vault_token_accessor: sandbox.vault_token_accessor, mode: sandbox.mode)
        safely(log) { call.call(ActivityCatalog::SANDBOX_STOP, stop.to_h) }
      end

      sig { params(log: Log, blk: T.proc.void).void }
      def self.safely(log, &blk)
        blk.call
      rescue StandardError => e
        log.call("cleanup step failed: #{e.message}")
      end
    end
  end
end

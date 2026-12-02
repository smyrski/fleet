# typed: strict
# frozen_string_literal: true

require "fleet/contracts"
require "fleet/taint"
require "fleet/workflows/state"
require "fleet/workflows/subagent_payloads"

module Fleet
  module Workflows
    # Taint across a spawn (design §12, §16). A child starts with its parent's trust and
    # untrusted inputs (SubagentPrepareInput#trust, RunInput#trust), so the taint gate
    # holds a tainted parent's delegated work to the same approvals the parent's own calls
    # would need: delegating does not launder what the parent read. Spawning itself is not
    # escalated, since nothing outward happens until the child calls a tool.
    #
    # The other way, a child's answer carries the child's taint when it ended (the run
    # outcome's trust, read back by subagent.collect): once the answer reaches the parent's
    # model, the parent's trust drops to the lower of the two and the child's untrusted
    # inputs join the parent's, named after the child. A child whose outcome was never
    # written (stopped by Temporal cancellation) reports no taint of its own.
    module SubagentTaint
      extend T::Sig

      sig { params(spec: Contracts::TaintSpec, state: State, handles: T::Array[Payloads::SubagentHandle]).void }
      def self.absorb(spec, state, handles)
        handles.each do |handle|
          out = T.must(handle.outcome)
          state.trust = out.trust if Taint.rank(spec, out.trust) < Taint.rank(spec, state.trust)
          out.tainted_by.each do |source|
            state.tainted_by = Taint.remember(state.tainted_by, "subagent #{handle.run_id}: #{source}")
          end
        end
      end
    end
  end
end

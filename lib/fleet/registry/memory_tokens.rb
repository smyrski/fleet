# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/registry/mount_tokens"
require "fleet/registry/approval_tokens"

module Fleet
  module Registry
    # The in-memory stores of run-scoped tokens (mount bearers, approval tokens), for
    # MemoryStore. Each is created on first use.
    module MemoryTokens
      extend T::Sig

      sig { returns(MountTokens) }
      def mount_tokens
        @mount_tokens ||= T.let(MemoryMountTokens.new, T.nilable(MountTokens))
      end

      sig { returns(ApprovalTokens) }
      def approval_tokens
        @approval_tokens ||= T.let(MemoryApprovalTokens.new, T.nilable(ApprovalTokens))
      end
    end
  end
end

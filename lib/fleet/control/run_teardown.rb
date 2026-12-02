# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"
require "fleet/registry"
require "fleet/control/vault"
require "fleet/control/sandbox_index"
require "fleet/control/sandbox/backend"

module Fleet
  module Control
    # What the reaper does to a run it found orphaned, or to a sandbox whose run is closed
    # (design §8.7, §10): stop the sandbox the index records, and end the run's credentials
    # through `Vault#revoke_run`, the path `sandbox.stop` takes: the run token by accessor
    # (and with it the tool token and every lease under either, a leased database user
    # included), the run's policies and tool token record, and the GitHub tokens the broker
    # minted; and revoke the run's mount bearers. The accessors come from the index and from the
    # run's `credential_issued` audits not followed by a `credential_revoked`, so a token
    # issued by a start that died before it was indexed is revoked too. Every step tolerates
    # "already gone"; every revocation and stop is audited with actor `reaper`.
    class RunTeardown
      extend T::Sig

      TOKEN_KIND = "vault_run_token"
      MOUNT_TOKEN_KIND = "mcp_mount_token"

      sig do
        params(store: Registry::Store, backends: T::Hash[String, Sandbox::Backend], vault: T.nilable(Vault),
               clock: T.proc.returns(Time)).void
      end
      def initialize(store:, backends:, vault:, clock:)
        @store = store
        @backends = backends
        @vault = vault
        @clock = clock
        @index = T.let(SandboxIndex.new(store: store, clock: clock), SandboxIndex)
      end

      # Stops the run's indexed sandbox (if any) and ends its credentials; true when a
      # sandbox was stopped.
      sig { params(run_id: String).returns(T::Boolean) }
      def call(run_id)
        entry = @index.lookup(run_id)
        if entry
          backend = @backends[entry.mode]
          raise Sandbox::Error, "no backend for mode #{entry.mode.inspect}" if backend.nil?

          backend.stop(run_id: run_id, sandbox_id: entry.sandbox_id)
        end
        revoked = revoke(run_id, entry&.accessor)
        return false if entry.nil?

        @index.clear(run_id)
        audit(run_id, "reaper.swept", { "sandbox_id" => entry.sandbox_id, "mode" => entry.mode,
                                        "token_revoked" => !revoked.empty? })
        true
      end

      # Ends the run's credentials; returns the accessors it revoked. The run's mount bearers
      # are revoked first, Vault or not. Without Vault there is nothing else to revoke. With
      # no accessor left, `revoke_run` still deletes the run's policies, its tool token
      # record and its GitHub tokens.
      sig { params(run_id: String, known: T.nilable(String)).returns(T::Array[String]) }
      def revoke(run_id, known)
        mounts = @store.mount_tokens.revoke_run(run_id, now: @clock.call.iso8601)
        audit(run_id, "credential_revoked", { "kind" => MOUNT_TOKEN_KIND, "count" => mounts }) if mounts.positive?
        approvals = @store.approval_tokens.revoke_run(run_id, now: @clock.call.iso8601)
        audit(run_id, "credential_revoked", { "kind" => "approval_token", "count" => approvals }) if approvals.positive?
        vault = @vault
        return [] if vault.nil?

        accessors = outstanding(run_id, known)
        vault.revoke_run(run_id: run_id, accessor: nil) if accessors.empty?
        accessors.each do |accessor|
          vault.revoke_run(run_id: run_id, accessor: accessor)
          audit(run_id, "credential_revoked", { "kind" => TOKEN_KIND, "accessor" => accessor })
        end
        accessors
      end

      private

      sig { params(run_id: String, known: T.nilable(String)).returns(T::Array[String]) }
      def outstanding(run_id, known)
        events = @store.audit_for_run(run_id)
        issued = accessors(events, "credential_issued")
        ([known].compact + issued).uniq - accessors(events, "credential_revoked")
      end

      sig { params(events: T::Array[Registry::AuditEvent], kind: String).returns(T::Array[String]) }
      def accessors(events, kind)
        events.filter_map do |event|
          accessor = event.detail["accessor"]
          accessor if event.kind == kind && event.detail["kind"] == TOKEN_KIND && accessor.is_a?(String)
        end
      end

      sig { params(run_id: String, kind: String, detail: T::Hash[String, T.untyped]).void }
      def audit(run_id, kind, detail)
        @store.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: kind, actor: "reaper", detail: detail,
                                                     created_at: @clock.call.iso8601))
      end
    end
  end
end

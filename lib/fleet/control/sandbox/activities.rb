# typed: strict
# frozen_string_literal: true

require "time"
require "temporalio/activity"
require "sorbet-runtime"
require "fleet/contracts"
require "fleet/registry"
require "fleet/control/components"
require "fleet/control/sandbox_index"
require "fleet/control/sandbox/backend"
require "fleet/control/sandbox/environment"

module Fleet
  module Control
    module Sandbox
      # Shared wiring for the two lifecycle activities. Instances are registered with the
      # worker, so collaborators are injected once at boot.
      class LifecycleActivity < Temporalio::Activity::Definition
        extend T::Sig

        TOKEN_SLACK_SECONDS = 600 # design §10: TTL = wallclock + 10m
        MOUNT_TOKEN_KIND = "mcp_mount_token"
        APPROVAL_TOKEN_KIND = "approval_token"

        sig do
          params(components: Components, process_env: T::Hash[String, T.nilable(String)],
                 clock: T.proc.returns(Time)).void
        end
        def initialize(components:, process_env: ENV.to_h, clock: -> { Time.now.utc })
          super()
          @config = T.let(components.config, Config)
          @store = T.let(components.store, Registry::Store)
          @backends = T.let(components.backends, T::Hash[String, Backend])
          @vault = T.let(components.vault, T.nilable(Vault))
          @process_env = process_env
          @clock = clock
          @index = T.let(SandboxIndex.new(store: @store, clock: clock), SandboxIndex)
        end

        private

        sig { params(mode: String).returns(Backend) }
        def backend_for(mode)
          @backends.fetch(mode) { raise Error, "no sandbox backend for mode #{mode.inspect}" }
        end

        sig { void }
        def heartbeat
          Temporalio::Activity::Context.current_or_nil&.heartbeat
        end

        # Revokes the run's mount bearers and unused approval tokens (ADR-0011); audited when
        # there were any.
        sig { params(run_id: String).void }
        def revoke_mount_tokens(run_id)
          revoked = @store.mount_tokens.revoke_run(run_id, now: @clock.call.iso8601)
          audit(run_id, "credential_revoked", { "kind" => MOUNT_TOKEN_KIND, "count" => revoked }) if revoked.positive?
          approvals = @store.approval_tokens.revoke_run(run_id, now: @clock.call.iso8601)
          return unless approvals.positive?

          audit(run_id, "credential_revoked",
                { "kind" => APPROVAL_TOKEN_KIND, "count" => approvals })
        end

        sig { params(run_id: String, kind: String, detail: T::Hash[String, T.untyped]).void }
        def audit(run_id, kind, detail)
          @store.record_audit(Registry::AuditEvent.new(run_id: run_id, kind: kind, detail: detail,
                                                       created_at: @clock.call.iso8601))
        end
      end

      # `sandbox.start`: issue the run token (and the tool token under it), mint the run's
      # mount bearer when a platform tool service is in the plan, start the sandbox, record
      # where it lives. Idempotent: a retry after the index was written returns the recorded
      # sandbox.
      class StartActivity < LifecycleActivity
        extend T::Sig

        activity_name "sandbox.start"

        sig { params(raw: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(raw)
          input = Contracts::SandboxStartInput.from_hash(raw)
          existing = @index.lookup(input.run_id)
          return output(existing).to_h if existing

          backend = backend_for(@config.sandbox_mode)
          token = issue_token(input)
          sandbox_id = start_sandbox(backend, input, token, mint_mount_token(input))
          entry = SandboxIndex::Entry.new(run_id: input.run_id, sandbox_id: sandbox_id, mode: backend.mode,
                                          task_queue: input.task_queue, accessor: token&.accessor,
                                          recorded_at: @clock.call.iso8601)
          @index.record(entry)
          audit(input.run_id, "sandbox.started", { "sandbox_id" => sandbox_id, "mode" => backend.mode,
                                                   "vault_token_accessor" => token&.accessor })
          output(entry).to_h
        end

        private

        sig { params(input: Contracts::SandboxStartInput).returns(T.nilable(Vault::RunToken)) }
        def issue_token(input)
          vault = @vault
          return nil unless vault

          token = vault.issue_run_token(run_id: input.run_id, plan: input.plan,
                                        ttl_seconds: input.wallclock_seconds + TOKEN_SLACK_SECONDS)
          audit(input.run_id, "credential_issued", { "kind" => "vault_run_token", "accessor" => token.accessor })
          token
        end

        # The run's bearer for the platform tool service mounts, when the plan has a platform
        # tool service: only its digest is stored, with the plan the sandbox starts with.
        sig { params(input: Contracts::SandboxStartInput).returns(T.nilable(String)) }
        def mint_mount_token(input)
          return nil unless input.plan.mcp_servers.any?(&:service)

          bearer, digest = Registry::MountTokens.mint
          @store.mount_tokens.issue(Registry::MountTokenRecord.new(digest: digest, run_id: input.run_id,
                                                                   plan: input.plan,
                                                                   created_at: @clock.call.iso8601))
          audit(input.run_id, "credential_issued", { "kind" => MOUNT_TOKEN_KIND })
          bearer
        end

        # A sandbox that fails to start must not leave a live token or bearer behind.
        sig do
          params(backend: Backend, input: Contracts::SandboxStartInput, token: T.nilable(Vault::RunToken),
                 mount_token: T.nilable(String)).returns(String)
        end
        def start_sandbox(backend, input, token, mount_token)
          backend.start(start_request(input, token, mount_token)) { heartbeat }
        rescue StandardError
          # A token exists only when Vault is configured.
          T.must(@vault).revoke_run(run_id: input.run_id, accessor: token.accessor) if token
          revoke_mount_tokens(input.run_id) unless mount_token.nil?
          raise
        end

        sig do
          params(input: Contracts::SandboxStartInput, token: T.nilable(Vault::RunToken),
                 mount_token: T.nilable(String)).returns(StartRequest)
        end
        def start_request(input, token, mount_token)
          env = Environment.build(config: @config, input: input, bundle_dir: Environment::BUNDLE_DIR,
                                  process_env: @process_env,
                                  scripts_port: @config.sandbox_mode == "local" ? 0 : nil)
          secrets = Environment.secrets(token&.token, appa_token: Environment.appa_token(@config, input.run_id),
                                                      mount_token: mount_token)
          StartRequest.new(input: input, env: env, secret_env: secrets)
        end

        sig { params(entry: SandboxIndex::Entry).returns(Contracts::SandboxStartOutput) }
        def output(entry)
          Contracts::SandboxStartOutput.new(sandbox_id: entry.sandbox_id, task_queue: entry.task_queue,
                                            vault_token_accessor: entry.accessor, mode: entry.mode)
        end
      end

      # `sandbox.stop`: tear the sandbox down, revoke the run token (which revokes the tool
      # token and every lease under either) and the run's mount bearers, clear the index.
      # Every step tolerates "already gone".
      class StopActivity < LifecycleActivity
        extend T::Sig

        activity_name "sandbox.stop"

        sig { params(raw: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
        def execute(raw)
          input = Contracts::SandboxStopInput.from_hash(raw)
          backend_for(input.mode).stop(run_id: input.run_id, sandbox_id: input.sandbox_id)
          heartbeat
          revoked = !revoke(input).nil?
          revoke_mount_tokens(input.run_id)
          @index.clear(input.run_id)
          audit(input.run_id, "sandbox.stopped", { "sandbox_id" => input.sandbox_id, "mode" => input.mode,
                                                   "token_revoked" => revoked })
          { "run_id" => input.run_id, "sandbox_id" => input.sandbox_id, "stopped" => true, "token_revoked" => revoked }
        end

        private

        # Returns the revoked accessor, or nil when there was nothing to revoke.
        sig { params(input: Contracts::SandboxStopInput).returns(T.nilable(String)) }
        def revoke(input)
          accessor = input.vault_token_accessor
          vault = @vault
          return nil if accessor.nil? || vault.nil?

          vault.revoke_run(run_id: input.run_id, accessor: accessor)
          audit(input.run_id, "credential_revoked", { "kind" => "vault_run_token", "accessor" => accessor })
          accessor
        end
      end
    end
  end
end

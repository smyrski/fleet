# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"
require "fleet/registry"
require "fleet/control/sandbox_index"
require "fleet/control/run_teardown"
require "fleet/control/sandbox/local_backend"

module Fleet
  module Control
    # The reaper's pass over local-mode sandboxes (design §8.7). It works from what the
    # local backend records under its sandbox root rather than from the sandbox index, so it
    # also finds processes the index never saw: an earlier start attempt, or a sandbox
    # spawned by `fleet run --local` against another registry. A sandbox whose run is
    # closed is stopped. One whose run this registry does not know is stopped only once its
    # spawner is gone (`orphaned`), since a live spawner may be running it for a registry
    # of its own. A sandbox whose run is active (pending, running, waiting) is never touched.
    # A stopped sandbox's run has its credentials ended too (RunTeardown#revoke), with the
    # accessor the index recorded, so a token outlives neither its process nor its run.
    class LocalSandboxSweep
      extend T::Sig

      sig do
        params(store: Registry::Store, backend: Sandbox::LocalBackend, teardown: RunTeardown,
               clock: T.proc.returns(Time)).void
      end
      def initialize(store:, backend:, teardown:, clock: -> { Time.now.utc })
        @store = store
        @backend = backend
        @teardown = teardown
        @clock = clock
        @index = T.let(SandboxIndex.new(store: store, clock: clock), SandboxIndex)
      end

      # Stops what should not be running; returns those runs' ids. A failure for one
      # sandbox is recorded in `errors` under its run id and the pass moves on.
      sig { params(errors: T::Hash[String, String]).returns(T::Array[String]) }
      def sweep(errors:)
        @backend.recorded.filter_map do |sandbox|
          run = @store.get_run(sandbox.run_id)
          next if keep?(run, sandbox)

          stop(sandbox, run)
          sandbox.run_id
        rescue StandardError => e
          errors[sandbox.run_id] = "#{e.class}: #{e.message}"
          nil
        end
      end

      private

      sig { params(run: T.nilable(Registry::RunRecord), sandbox: Sandbox::LocalBackend::Recorded).returns(T::Boolean) }
      def keep?(run, sandbox)
        return !sandbox.orphaned if run.nil?

        Registry::Ledger::ACTIVE_STATUSES.include?(run.status)
      end

      sig { params(sandbox: Sandbox::LocalBackend::Recorded, run: T.nilable(Registry::RunRecord)).void }
      def stop(sandbox, run)
        run_id = sandbox.run_id
        sandbox_id = "#{Sandbox::LocalBackend::MODE}:#{sandbox.pid}"
        @backend.stop(run_id: run_id, sandbox_id: sandbox_id)
        entry = @index.lookup(run_id)
        @teardown.revoke(run_id, entry&.accessor)
        @index.clear(run_id) if entry
        @store.record_audit(Registry::AuditEvent.new(
                              run_id: run_id, kind: "reaper.local_sandbox_stopped", actor: "reaper",
                              detail: { "sandbox_id" => sandbox_id, "run_status" => run ? run.status : "unknown",
                                        "orphaned" => sandbox.orphaned },
                              created_at: @clock.call.iso8601
                            ))
      end
    end
  end
end

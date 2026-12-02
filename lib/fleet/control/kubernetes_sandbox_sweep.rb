# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"
require "fleet/registry"
require "fleet/control/run_teardown"
require "fleet/control/sandbox/kubernetes_backend"

module Fleet
  module Control
    # The reaper's pass over Kubernetes sandboxes (design §8.7, §9.1). It works from the
    # objects in the sandbox namespace, labelled with their run id, rather than from the
    # sandbox index, so it also finds what the index never saw (a start that died before it
    # recorded its pod) or no longer holds. A run's pod, Secret, NetworkPolicy and
    # ServiceAccount are deleted when its run is closed, or when the registry does not know
    # the run and every object is older than `grace_ms` (a start may be writing its run
    # first). A run that is active is never touched. Each deleted run's credentials end
    # through RunTeardown, and a `reaper.kubernetes_sandbox_deleted` audit lists what went.
    # At most `batch` runs are handled per tick.
    class KubernetesSandboxSweep
      extend T::Sig

      BATCH = 50

      sig do
        params(store: Registry::Store, backend: Sandbox::KubernetesBackend, teardown: RunTeardown,
               clock: T.proc.returns(Time), grace_ms: Integer, batch: Integer).void
      end
      def initialize(store:, backend:, teardown:, clock:, grace_ms:, batch: BATCH) # rubocop:disable Metrics/ParameterLists
        @store = store
        @backend = backend
        @teardown = teardown
        @clock = clock
        @grace_ms = grace_ms
        @batch = batch
      end

      # Deletes what should not be there; returns those runs' ids. A failure for one run is
      # recorded in `errors` under its id and the pass moves on.
      sig { params(errors: T::Hash[String, String]).returns(T::Array[String]) }
      def sweep(errors:)
        now = @clock.call
        doomed = @backend.recorded.group_by(&:run_id).filter_map do |run_id, objects|
          run = @store.get_run(run_id)
          [run_id, run, objects] unless keep?(run, objects, now)
        end
        doomed.first(@batch).filter_map do |run_id, run, objects|
          delete(run_id, run, objects, now)
          run_id
        rescue StandardError => e
          errors[run_id] = "#{e.class}: #{e.message}"
          nil
        end
      end

      private

      sig do
        params(run: T.nilable(Registry::RunRecord), objects: T::Array[Sandbox::KubernetesBackend::Recorded], now: Time)
          .returns(T::Boolean)
      end
      def keep?(run, objects, now)
        return Registry::Ledger::ACTIVE_STATUSES.include?(run.status) if run

        cutoff = epoch_ms(now) - @grace_ms
        objects.any? do |object|
          created = object.created_at
          created.nil? || epoch_ms(Time.iso8601(created)) > cutoff
        end
      end

      sig do
        params(run_id: String, run: T.nilable(Registry::RunRecord),
               objects: T::Array[Sandbox::KubernetesBackend::Recorded], now: Time).void
      end
      def delete(run_id, run, objects, now)
        indexed = @teardown.call(run_id) # the indexed sandbox and the run's credentials
        objects.each { |object| @backend.delete(object) }
        @store.record_audit(Registry::AuditEvent.new(
                              run_id: run_id, kind: "reaper.kubernetes_sandbox_deleted", actor: "reaper",
                              detail: { "objects" => objects.map { |o| "#{o.kind}/#{o.name}" },
                                        "run_status" => run ? run.status : "unknown",
                                        "indexed" => indexed },
                              created_at: now.iso8601
                            ))
      end

      sig { params(time: Time).returns(Integer) }
      def epoch_ms(time) = (time.to_i * 1000) + (time.nsec / 1_000_000)
    end
  end
end

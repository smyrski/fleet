# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"

module Fleet
  module Control
    module Sandbox
      # What a backend needs to bring up one run's sandbox. `env` is everything the sandbox
      # process sees except secrets; `secret_env` is delivered out of band (a Kubernetes
      # Secret, or the child process environment locally) and never appears in a manifest
      # or activity result.
      class StartRequest < T::Struct
        const :input, Contracts::SandboxStartInput
        const :env, T::Hash[String, String]
        const :secret_env, T::Hash[String, String], default: {}
      end

      # A sandbox backend owns the lifecycle of the per-run worker (design §9.1): start it
      # with the given environment, wait until it is ready, and tear it down. `stop` must be
      # idempotent so Temporal retries and the reaper can call it on an already-gone sandbox.
      class Backend
        extend T::Sig
        extend T::Helpers

        abstract!

        sig { abstract.returns(String) }
        def mode; end

        # Returns the sandbox id ("local:<pid>" or "k8s:<namespace>/<pod>"). `heartbeat` is
        # invoked while waiting for readiness so the activity can keep its lease.
        sig { abstract.params(request: StartRequest, heartbeat: T.proc.void).returns(String) }
        def start(request, &heartbeat); end

        sig { abstract.params(run_id: String, sandbox_id: String).void }
        def stop(run_id:, sandbox_id:); end
      end

      class Error < StandardError; end
    end
  end
end

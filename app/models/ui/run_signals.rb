# typed: strict
# frozen_string_literal: true

module Ui
  # Sends a signal to a run's workflow the same way the gateway does (design §8.6): to the
  # workflow the run's row names (Fleet::Gateway::RunWorkflow), through the shared Launcher.
  class RunSignals
    extend T::Sig

    # The signal could not be delivered; the message is safe to show to the user.
    class Undeliverable < StandardError; end

    sig { params(store: Fleet::Registry::Store, launcher: Fleet::Gateway::Launcher).void }
    def initialize(store:, launcher:)
      @store = store
      @launcher = launcher
    end

    # Returns the workflow id the signal was delivered to.
    sig do
      params(run_id: String, name: String, payload: T::Hash[String, T.untyped], actor: String).returns(String)
    end
    def deliver(run_id, name, payload, actor: "platform")
      raise Undeliverable, "unsupported signal #{name}" unless Fleet::Gateway::Launcher::SIGNALS.include?(name)

      workflow_id = workflow_id_for(run_id)
      delivered = @launcher.signal(workflow_id, name, payload)
      raise Undeliverable, "the workflow for run #{run_id} is not running" unless delivered

      Fleet::Gateway::RunWorkflow.audit_signal(@store, run_id: run_id, name: name, actor: actor,
                                                       workflow_id: workflow_id)
      workflow_id
    end

    private

    sig { params(run_id: String).returns(String) }
    def workflow_id_for(run_id)
      run = @store.get_run(run_id) or raise Undeliverable, "unknown run #{run_id}"
      refusal = Fleet::Gateway::RunWorkflow.refusal(run, namespace: @launcher.namespace)
      raise Undeliverable, refusal if refusal

      T.must(run.workflow_id)
    end
  end
end

# typed: strict
# frozen_string_literal: true

module Gateway
  # POST /runs/:run_id/signals/:name — forwards the JSON body as the signal argument to the
  # run's workflow (design §8.6), the one its row names (Fleet::Gateway::RunWorkflow): a run
  # that names none, lives in another Temporal namespace, or has finished is not signaled.
  class SignalsController < BaseController
    extend T::Sig

    sig { void }
    def create
      body = authenticate!("api", methods: [:bearer])
      name = params[:name].to_s
      run_id = params[:run_id].to_s
      unless Fleet::Gateway::Launcher::SIGNALS.include?(name)
        raise Fleet::Gateway::HttpError.new(400, "unsupported signal #{name}")
      end

      payload = body.strip.empty? ? {} : JSON.parse(body)
      return record_authority_decision(run_id, payload) if authority_decision?(name, payload)

      workflow_id = workflow_id_for(run_id)
      delivered = runtime.launcher.signal(workflow_id, name, payload)
      raise Fleet::Gateway::HttpError.new(404, "workflow for run #{run_id} is not running") unless delivered

      Fleet::Gateway::RunWorkflow.audit_signal(runtime.store, run_id: run_id, name: name, actor: "api",
                                                              workflow_id: workflow_id)

      render json: { run_id: run_id, workflow_id: workflow_id, signal: name, delivered: true }, status: :accepted
    end

    private

    # An approval for a request the OpenAPPA authority endpoint opened is recorded in the
    # registry, where the run's next consult reads it, and then signaled to the workflow
    # (Authority#record_decision), which waits on it when its remedy call asked.
    sig { params(name: String, payload: T.untyped).returns(T::Boolean) }
    def authority_decision?(name, payload)
      return false unless name == "approval" && payload.is_a?(Hash)

      Fleet::Gateway::Authority.owns?(payload["request_id"].to_s)
    end

    sig { params(run_id: String, payload: T::Hash[String, T.untyped]).void }
    def record_authority_decision(run_id, payload)
      decision = runtime.authority.record_decision(run_id, payload)
      render json: { run_id: run_id, request_id: decision.request_id, approved: decision.approved, recorded: true },
             status: :accepted
    end

    sig { params(run_id: String).returns(String) }
    def workflow_id_for(run_id)
      run = runtime.store.get_run(run_id) or raise Fleet::Gateway::HttpError.new(404, "unknown run #{run_id}")
      refusal = Fleet::Gateway::RunWorkflow.refusal(run, namespace: runtime.launcher.namespace)
      raise Fleet::Gateway::HttpError.new(404, refusal) if refusal

      T.must(run.workflow_id)
    end
  end
end

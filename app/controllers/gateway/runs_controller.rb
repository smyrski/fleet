# typed: strict
# frozen_string_literal: true

module Gateway
  # The run API (design §7.1 "API / CLI"): read a run, start a run.
  class RunsController < BaseController
    extend T::Sig

    # GET /runs/:run_id
    sig { void }
    def show
      authenticate!("api", methods: [:bearer])
      run_id = params[:run_id].to_s
      run = runtime.store.get_run(run_id) or raise Fleet::Gateway::HttpError.new(404, "unknown run #{run_id}")
      render json: run.to_h
    end

    # POST /api/runs — {team, agent, input, dedupe_key?, caller?}. Without a dedupe key the
    # event id is used, so API-started runs are parallel by default.
    sig { void }
    def create
      body = parse_object(authenticate!("api", methods: [:bearer]))
      team, name = body.values_at("team", "agent")
      unless team.is_a?(String) && name.is_a?(String)
        raise Fleet::Gateway::HttpError.new(400, "team and agent are required strings")
      end

      input = body.fetch("input", {})
      raise Fleet::Gateway::HttpError.new(400, "input must be an object") unless input.is_a?(Hash)

      id = Fleet::Gateway::Ids.event_id
      dedupe = body["dedupe_key"]
      event = Fleet::Contracts::TriggerEvent.new(
        id: id, source: "api", received_at: Fleet::Gateway::Ids.now,
        agent: Fleet::Contracts::AgentRef.new(team: team, name: name),
        dedupe_key: dedupe.is_a?(String) && !dedupe.empty? ? dedupe : id,
        caller: caller_from(body["caller"]), payload: input
      )
      respond_with_outcome(ingress.accept(event))
    end

    private

    sig { params(value: T.untyped).returns(Fleet::Contracts::Caller) }
    def caller_from(value)
      if value.is_a?(Hash) && value["type"].is_a?(String) && value["id"].is_a?(String)
        Fleet::Contracts::Caller.new(type: value["type"], id: value["id"])
      else
        Fleet::Contracts::Caller.new(type: "service", id: "api")
      end
    end
  end
end

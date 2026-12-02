# typed: strict
# frozen_string_literal: true

module Ui
  # POST /ui/agents/:team/:name/rollout/:decision — the Promote and Roll back buttons on an
  # agent page during a canary (design §6). The decision goes through Rollout::Manager,
  # recorded under the signed-in user, and the browser returns to the agent page with the
  # outcome as a flash message. Only users who can see the agent's team may decide.
  class RolloutsController < BaseController
    extend T::Sig

    DECISIONS = %w[promote rollback].freeze

    sig { void }
    def create
      ref = Fleet::Contracts::AgentRef.new(team: params[:team].to_s, name: params[:name].to_s)
      authorize_team!(ref.team)
      decision = params[:decision].to_s
      raise NotFound, "unsupported rollout decision #{decision}" unless DECISIONS.include?(decision)

      begin
        rollout = decide(ref, decision)
        flash[:notice] = "Rollout #{rollout.id} #{rollout.status.tr('_', ' ')} by #{user.id}."
      rescue Fleet::Rollout::Manager::Error => e
        flash[:alert] = "Not decided: #{e.message}."
      end
      redirect_to ui_agent_path(ref.team, ref.name), status: :see_other
    end

    private

    sig { params(ref: Fleet::Contracts::AgentRef, decision: String).returns(Fleet::Registry::RolloutRecord) }
    def decide(ref, decision)
      manager = Fleet::Rollout::Manager.new(store: Runtime.store)
      actor = "ui:#{user.id}"
      decision == "promote" ? manager.promote(ref, actor: actor) : manager.rollback(ref, actor: actor)
    end
  end
end

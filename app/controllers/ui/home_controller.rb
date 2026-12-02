# typed: strict
# frozen_string_literal: true

module Ui
  # GET /ui — health landing: counts of what needs attention right now, for the user's teams.
  class HomeController < BaseController
    extend T::Sig

    sig { void }
    def show
      render :show, locals: {
        running: queries.active_run_count(teams: teams),
        pending_approvals: queries.pending_approvals(teams: teams).size,
        active_agents: queries.active_agents(teams: teams).size,
        spend_today: queries.spend_by_agent(since: ::Registry::Queries.today_start, teams: teams).values.sum,
        recent_runs: queries.runs(teams: teams, limit: 10)
      }
    end
  end
end

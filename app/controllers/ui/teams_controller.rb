# typed: strict
# frozen_string_literal: true

module Ui
  # GET /ui/teams/:team — one team's spend (design §17 "team spend"): totals for today and
  # the month, per agent with its quota caps, per model, and the team's recent runs. Spend
  # is summed from the cost ledger rows. The team quota section shows the quota ledger
  # instead (settled spend plus open reservations, what admission compares) against the
  # platform-owned team caps (design §13), with the team's recently refused triggers.
  class TeamsController < BaseController
    extend T::Sig

    RECENT_RUNS = 50
    RECENT_REFUSALS = 20

    sig { void }
    def show
      team = params[:team].to_s
      authorize_team!(team)
      today_start = ::Registry::Queries.today_start
      month_start = ::Registry::Queries.month_start
      agents = SpendRow.merge(queries.spend_by_agent(since: today_start, teams: [team]),
                              queries.spend_by_agent(since: month_start, teams: [team]))
      render :show, locals: {
        team: team, agents: agents, total: SpendRow.total(agents),
        models: SpendRow.merge(queries.spend_by_model(team: team, since: today_start),
                               queries.spend_by_model(team: team, since: month_start)),
        quotas: queries.active_agents(teams: [team]).to_h { |v| ["#{v.team}/#{v.name}", v.plan.quotas] },
        runs: queries.runs(team: team, limit: RECENT_RUNS), **team_quota(team)
      }
    end

    private

    # The team's caps, its quota-ledger use, and its recently refused triggers.
    sig { params(team: String).returns(T::Hash[Symbol, T.untyped]) }
    def team_quota(team)
      { team_cap: Fleet::Gateway::Runtime.config.team_caps.for(team),
        team_quota: SpendRow.from_team_usage(team, queries.team_quota_usage(team)),
        refusals: queries.refused_triggers(team: team, limit: RECENT_REFUSALS) }
    end
  end
end

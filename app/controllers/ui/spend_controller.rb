# typed: strict
# frozen_string_literal: true

module Ui
  # GET /ui/spend — the cost ledger (design §13) rolled up per team and per agent for today
  # and the current month, over the teams the user may see. Amounts are integer micro-USD.
  class SpendController < BaseController
    extend T::Sig

    sig { void }
    def show
      today = queries.spend_by_agent(since: ::Registry::Queries.today_start, teams: teams)
      month = queries.spend_by_agent(since: ::Registry::Queries.month_start, teams: teams)
      agents = SpendRow.merge(today, month)
      render :show, locals: { agents: agents, teams: SpendRow.by_team(agents) }
    end
  end
end

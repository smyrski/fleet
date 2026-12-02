# typed: strict
# frozen_string_literal: true

module Ui
  # Chargeback in the web UI (design §13 "Chargeback", §17): what each team is charged for
  # a month, from the cost ledger.
  #
  #   GET /ui/chargeback?period=YYYY-MM             every visible team's statement
  #   GET /ui/chargeback/:team?period=YYYY-MM       one team's statement by cost center,
  #                                                 agent, model and line (`.csv` downloads it)
  #
  # The period defaults to the current month (an open preview until it is closed). Amounts
  # are integer micro-USD; the CSV download is the API's CSV for the team.
  class ChargebackController < BaseController
    extend T::Sig

    sig { void }
    def index
      book, period = setup
      report = book&.period(period)&.for_teams(teams)
      render :index, locals: { period: period, report: report, periods: book&.periods || [] }
    end

    sig { void }
    def show
      team = params[:team].to_s
      authorize_team!(team)
      book, period = setup
      report = book&.period(period)&.for_teams([team])
      if report && params[:format].to_s == "csv"
        return send_data(report.to_csv, type: "text/csv", disposition: "attachment",
                                        filename: "fleet-chargeback-#{period}-#{team}.csv")
      end

      render :show, locals: { team: team, period: period, report: report, statement: report&.statements&.first }
    end

    private

    # The book (nil without the Postgres registry) and the requested month.
    sig { returns([T.nilable(Fleet::Registry::ActiveRecordStore::ChargebackBook), Fleet::Chargeback::Period]) }
    def setup
      store = Runtime.store
      book = store.is_a?(Fleet::Registry::ActiveRecordStore) ? store.chargeback(cost_centers) : nil
      [book, requested_period]
    end

    sig { returns(Fleet::Chargeback::Period) }
    def requested_period
      text = filter(:period)
      return Fleet::Chargeback::Period.of(Time.now.utc.iso8601) if text.nil?

      Fleet::Chargeback::Period.parse(text)
    rescue Fleet::Chargeback::InvalidWindow => e
      raise NotFound, e.message
    end

    sig { returns(Fleet::Chargeback::CostCenters) }
    def cost_centers = Fleet::Gateway::Runtime.config.cost_centers
  end
end

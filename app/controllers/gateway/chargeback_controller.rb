# typed: strict
# frozen_string_literal: true

module Gateway
  # The chargeback API (design §13 "Chargeback"), behind the `api` bearer secret; `fleet
  # chargeback` drives it.
  #
  #   GET  /api/chargeback/statements?period=YYYY-MM[&team=a,b][&format=csv]
  #   GET  /api/chargeback/statements?from=2026-10-01&to=2026-10-15[&team=...][&format=csv]
  #   GET  /api/chargeback/periods
  #   POST /api/chargeback/periods/:period/close   {actor?}
  #
  # A period answers its closed snapshot, or while open a preview of what closing it would
  # bill; a date range answers live ledger sums. JSON by default, CSV with `format=csv` (or
  # a `.csv` path). Closing is idempotent: 201 when this call closed the month, 200 with
  # the same statements when it already was, 409 when it may not be closed yet.
  class ChargebackController < BaseController
    extend T::Sig

    # GET /api/chargeback/statements
    sig { void }
    def statements
      authenticate!("api", methods: [:bearer])
      period = params[:period].to_s
      report = period.empty? ? book.range(window) : book.period(Fleet::Chargeback::Period.parse(period))
      respond(report.for_teams(teams))
    rescue Fleet::Chargeback::InvalidWindow => e
      raise Fleet::Gateway::HttpError.new(400, e.message)
    end

    # GET /api/chargeback/periods
    sig { void }
    def periods
      authenticate!("api", methods: [:bearer])
      render json: { "periods" => book.periods.map(&:to_h) }
    end

    # POST /api/chargeback/periods/:period/close
    sig { void }
    def close
      body = parse_object(authenticate!("api", methods: [:bearer]))
      report, created = book.close(Fleet::Chargeback::Period.parse(params[:period].to_s), actor: actor(body))
      render json: report.to_h, status: created ? :created : :ok
    rescue Fleet::Chargeback::InvalidWindow => e
      raise Fleet::Gateway::HttpError.new(400, e.message)
    rescue Fleet::Chargeback::CloseRefused => e
      raise Fleet::Gateway::HttpError.new(409, e.message)
    end

    private

    sig { returns(Fleet::Registry::ActiveRecordStore::ChargebackBook) }
    def book
      store = runtime.store
      unless store.is_a?(Fleet::Registry::ActiveRecordStore)
        raise Fleet::Gateway::HttpError.new(501, "chargeback needs the Postgres registry")
      end

      store.chargeback(runtime.config.cost_centers)
    end

    sig { returns(Fleet::Chargeback::Window) }
    def window
      from = params[:from].to_s
      to = params[:to].to_s
      raise Fleet::Gateway::HttpError.new(400, "give period=YYYY-MM, or from and to") if from.empty? || to.empty?

      Fleet::Chargeback::Window.parse(from, to)
    end

    # `team=a,b` narrows the report; nil: every team.
    sig { returns(T.nilable(T::Array[String])) }
    def teams
      list = params[:team].to_s.split(",").map(&:strip).reject(&:empty?)
      list.empty? ? nil : list
    end

    sig { params(report: Fleet::Chargeback::Report).void }
    def respond(report)
      format = params[:format].to_s
      format = "json" if format.empty?
      unless Fleet::Chargeback::Report::FORMATS.include?(format)
        raise Fleet::Gateway::HttpError.new(400, "format must be json or csv")
      end

      return render json: report.to_h if format == "json"

      send_data report.to_csv, type: "text/csv", disposition: "attachment", filename: filename(report)
    end

    sig { params(report: Fleet::Chargeback::Report).returns(String) }
    def filename(report)
      span = report.period || "#{report.from[0, 10]}_#{report.to[0, 10]}"
      "fleet-chargeback-#{span}-#{report.status}.csv"
    end

    # Who closed the month, as the caller states it ("api" when it does not).
    sig { params(body: T::Hash[String, T.untyped]).returns(String) }
    def actor(body)
      value = body["actor"]
      value.is_a?(String) && !value.strip.empty? ? "api:#{value.strip}" : "api"
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "fleet/chargeback/closed_period"
require "fleet/chargeback/cost_centers"
require "fleet/chargeback/period"
require "fleet/chargeback/report"
require "fleet/registry/active_record_store/rows"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # Chargeback over the cost ledger (design §13 "Chargeback"). Every amount is a
      # `SUM(bigint)` of `costs.cost_usd_micros` grouped by the database, so a statement is
      # exactly the ledger rows it names.
      #
      # Roll-up: a ledger row is billed to the team that owns its run tree's root
      # (`costs.root_run_id`'s run), under that root agent, so a subagent's spend (in any
      # team) is charged to whoever started the work; `spent_by` keeps the agent that made
      # the call.
      #
      # Closing a month stamps every unbilled row created before the month's end with
      # `billed_period` and snapshots each team's statement. A row is stamped once, so it is
      # billed once: one that lands after its month closed (a late retry, a run crossing
      # midnight) stays unbilled until the next close bills it as an adjustment line under
      # its own origin month. Closes are serialized by a row lock (`counters`
      # `chargeback:close`) and keyed by the period, so a repeated or concurrent close
      # returns the first one's statements.
      class ChargebackBook
        extend T::Sig

        Clock = T.type_alias { T.proc.returns(String) }
        LOCK = "chargeback:close"

        ROOT_JOIN = "LEFT JOIN runs roots ON roots.run_id = costs.root_run_id"
        GROUP = [
          "COALESCE(roots.team, costs.team)", "COALESCE(roots.name, costs.name)", "costs.team || '/' || costs.name",
          "costs.provider", "costs.model", "SUBSTR(costs.created_at, 1, 7)"
        ].freeze
        CLOSED_MONTH = "SUBSTR(costs.created_at, 1, 7) IN (SELECT period FROM chargeback_periods)"

        sig { params(cost_centers: Chargeback::CostCenters, clock: Clock).void }
        def initialize(cost_centers:, clock: -> { Time.now.utc.iso8601 })
          @cost_centers = cost_centers
          @clock = clock
        end

        # Every team's spend over an arbitrary window, live from the ledger.
        sig { params(window: Chargeback::Window).returns(Chargeback::Report) }
        def range(window)
          scope = ::Registry::Cost.where(created_at: window.from...window.to)
          report(scope, status: "range", from: window.from, to: window.to)
        end

        # A month's statements: the closed snapshot, or while it is open a preview of what
        # closing it now would bill (its own rows plus late rows of closed months).
        sig { params(period: Chargeback::Period).returns(Chargeback::Report) }
        def period(period)
          closed(period) || report(pending(period), status: "open", from: period.starts_at, to: period.ends_at,
                                                    period: period.to_s)
        end

        # The closed month's snapshot, or nil while it is open.
        sig { params(period: Chargeback::Period).returns(T.nilable(Chargeback::Report)) }
        def closed(period)
          row = ::Registry::ChargebackPeriod.find_by(period: period.to_s)
          return nil if row.nil?

          closing = Chargeback::ClosedPeriod.from_row(row.attributes)
          statements = ::Registry::ChargebackStatement.where(period: period.to_s).order(:team).map do |statement|
            Chargeback::Statement.from_h(JSON.parse(statement.attributes.fetch("document")))
          end
          Chargeback::Report.new(status: "closed", from: period.starts_at, to: period.ends_at, period: period.to_s,
                                 closed_at: closing.closed_at, closed_by: closing.closed_by, statements: statements,
                                 ledger_usd_micros: micros(::Registry::Cost.where(billed_period: period.to_s)))
        end

        # Closes the month: stamps its rows, stores one statement per team and a
        # `chargeback.closed` audit event, all in one transaction. The report and whether
        # this call closed it (false: it was already closed, and nothing changed). Raises
        # Chargeback::CloseRefused for a month that has not ended or one with an earlier
        # month still open.
        sig { params(period: Chargeback::Period, actor: String).returns([Chargeback::Report, T::Boolean]) }
        def close(period, actor:)
          created = ::Registry::ChargebackPeriod.transaction do
            lock
            next false if ::Registry::ChargebackPeriod.exists?(period: period.to_s)

            check_closable(period, @clock.call)
            stamp(period, actor)
            true
          end
          [T.must(closed(period)), created]
        end

        # Every closed month, newest first.
        sig { returns(T::Array[Chargeback::ClosedPeriod]) }
        def periods
          ::Registry::ChargebackPeriod.order(period: :desc).map { |row| Chargeback::ClosedPeriod.from_row(row.attributes) }
        end

        private

        sig do
          params(scope: T.untyped, status: String, from: String, to: String, period: T.nilable(String))
            .returns(Chargeback::Report)
        end
        def report(scope, status:, from:, to:, period: nil)
          statements = Chargeback::Statement.build(lines(scope), cost_centers: @cost_centers, status: status,
                                                                 from: from, to: to, period: period)
          Chargeback::Report.new(status: status, from: from, to: to, period: period, statements: statements,
                                 ledger_usd_micros: micros(scope))
        end

        # The ledger rows of `scope` grouped into lines by the database.
        sig { params(scope: T.untyped).returns(T::Array[Chargeback::Line]) }
        def lines(scope)
          columns = GROUP.map { |sql| Arel.sql(sql) }
          rows = scope.joins(ROOT_JOIN).group(*columns)
                      .pluck(*columns, Arel.sql("COUNT(*)"), Arel.sql("CAST(SUM(costs.cost_usd_micros) AS BIGINT)"))
          rows.map do |row|
            team, agent, spent_by, provider, model, origin, calls, micros = row
            Chargeback::Line.new(team: team, agent: agent, spent_by: spent_by, provider: provider, model: model,
                                 origin_period: origin, calls: Integer(calls), cost_usd_micros: Integer(micros))
          end
        end

        # What closing `period` would bill: unbilled rows of the month, and unbilled rows of
        # earlier months that are already closed (adjustments).
        sig { params(period: Chargeback::Period).returns(T.untyped) }
        def pending(period)
          ::Registry::Cost.where(billed_period: nil).where(created_at: ...period.ends_at)
                          .where("costs.created_at >= ? OR #{CLOSED_MONTH}", period.starts_at)
        end

        sig { params(period: Chargeback::Period, now: String).void }
        def check_closable(period, now)
          unless period.ended?(now)
            raise Chargeback::CloseRefused, "#{period} has not ended (it ends #{period.ends_at})"
          end

          earliest = ::Registry::Cost.where(billed_period: nil).where(created_at: ...period.starts_at)
                                     .where.not(Arel.sql(CLOSED_MONTH)).minimum(:created_at)
          return if earliest.nil?

          raise Chargeback::CloseRefused,
                "#{Chargeback::Period.of(earliest)} holds unbilled spend and is not closed: close it before #{period}"
        end

        sig { params(period: Chargeback::Period, actor: String).void }
        def stamp(period, actor)
          now = @clock.call
          rows = pending(period).update_all(billed_period: period.to_s)
          billed = ::Registry::Cost.where(billed_period: period.to_s)
          statements = Chargeback::Statement.build(lines(billed), cost_centers: @cost_centers, status: "closed",
                                                                  from: period.starts_at, to: period.ends_at,
                                                                  period: period.to_s, closed_at: now, closed_by: actor)
          statements.each { |statement| store(statement, now) }
          record(period, actor, now, rows, statements)
        end

        sig { params(statement: Chargeback::Statement, now: String).void }
        def store(statement, now)
          ::Registry::ChargebackStatement.create!(
            "period" => statement.period, "team" => statement.team,
            "format_version" => Chargeback::Statement::FORMAT_VERSION, "total_usd_micros" => statement.total_usd_micros,
            "adjustments_usd_micros" => statement.adjustments_usd_micros,
            "unmapped_usd_micros" => statement.unmapped_usd_micros, "document" => statement.to_json_document,
            "digest" => statement.digest, "closed_at" => now
          )
        end

        sig do
          params(period: Chargeback::Period, actor: String, now: String, rows: Integer,
                 statements: T::Array[Chargeback::Statement]).void
        end
        def record(period, actor, now, rows, statements)
          total = statements.sum(0, &:total_usd_micros)
          adjustments = statements.sum(0, &:adjustments_usd_micros)
          ::Registry::ChargebackPeriod.create!("period" => period.to_s, "closed_at" => now, "closed_by" => actor,
                                               "statements" => statements.size, "rows" => rows,
                                               "total_usd_micros" => total, "adjustments_usd_micros" => adjustments)
          detail = { "period" => period.to_s, "teams" => statements.map(&:team), "rows" => rows,
                     "total_usd_micros" => total, "adjustments_usd_micros" => adjustments,
                     "unmapped_usd_micros" => statements.sum(0, &:unmapped_usd_micros),
                     "statements" => statements.to_h { |s| [s.team, s.digest] } }
          ::Registry::AuditEvent.create!(Rows.audit_row(AuditEvent.new(kind: "chargeback.closed", actor: actor,
                                                                       detail: detail, created_at: now)))
        end

        sig { void }
        def lock
          ::Registry::Counter.insert({ "key" => LOCK, "value" => 0 }) # ON CONFLICT DO NOTHING
          ::Registry::Counter.lock.find_by!(key: LOCK)
        end

        sig { params(scope: T.untyped).returns(Integer) }
        def micros(scope) = ActiveRecordStore.micros_sum(scope, :cost_usd_micros)
      end

      # The chargeback book over this registry, booking to `cost_centers`.
      sig { params(cost_centers: Chargeback::CostCenters).returns(ChargebackBook) }
      def chargeback(cost_centers) = ChargebackBook.new(cost_centers: cost_centers)
    end
  end
end

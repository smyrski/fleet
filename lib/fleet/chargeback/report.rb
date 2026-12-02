# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"
require "fleet/money"
require "fleet/chargeback/statement"

module Fleet
  module Chargeback
    # Every team's statement for one window (design §13 "Chargeback"), with the ledger's
    # own total over the same rows (`ledger_usd_micros`, a separate SUM in the database)
    # so a reader can see the statements reconcile. Rendered as JSON or CSV.
    class Report < T::Struct
      extend T::Sig

      FORMATS = %w[json csv].freeze
      CSV_COLUMNS = %w[period from to status team cost_center unmapped agent spent_by provider model origin_period
                       adjustment calls cost_usd_micros cost_usd].freeze

      const :status, String
      const :from, String
      const :to, String
      const :period, T.nilable(String), default: nil
      const :closed_at, T.nilable(String), default: nil
      const :closed_by, T.nilable(String), default: nil
      const :statements, T::Array[Statement], default: []
      const :ledger_usd_micros, Integer, default: 0

      sig { returns(Integer) }
      def total_usd_micros = statements.sum(0, &:total_usd_micros)

      sig { returns(Integer) }
      def adjustments_usd_micros = statements.sum(0, &:adjustments_usd_micros)

      sig { returns(Integer) }
      def unmapped_usd_micros = statements.sum(0, &:unmapped_usd_micros)

      # True when the statements add up to the ledger's own sum, to the micro.
      sig { returns(T::Boolean) }
      def reconciled? = total_usd_micros == ledger_usd_micros

      # The report narrowed to `teams` (nil: all).
      sig { params(teams: T.nilable(T::Array[String])).returns(Report) }
      def for_teams(teams)
        return self if teams.nil?

        kept = statements.select { |s| teams.include?(s.team) }
        Report.new(status: status, from: from, to: to, period: period, closed_at: closed_at, closed_by: closed_by,
                   statements: kept, ledger_usd_micros: kept.sum(0, &:total_usd_micros))
      end

      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        { "format" => Statement::FORMAT, "status" => status, "period" => period, "from" => from, "to" => to,
          "closed_at" => closed_at, "closed_by" => closed_by, "currency" => "USD",
          "total_usd_micros" => total_usd_micros, "adjustments_usd_micros" => adjustments_usd_micros,
          "unmapped_usd_micros" => unmapped_usd_micros, "ledger_usd_micros" => ledger_usd_micros,
          "reconciled" => reconciled?, "statements" => statements.map(&:to_h) }
      end

      # One CSV row per statement line, every team, with a header. Amounts are integer
      # micros and the same amount as an exact six-place decimal; no floats anywhere.
      sig { returns(String) }
      def to_csv
        rows = statements.flat_map do |statement|
          statement.lines.map { |line| csv_row(statement, line) }
        end
        Report.csv([CSV_COLUMNS, *rows])
      end

      sig { params(format: String).returns(String) }
      def render(format) = format == "csv" ? to_csv : JSON.generate(to_h)

      # RFC 4180 text: a field holding a comma, a quote or a line break is quoted, with its
      # quotes doubled; lines end in CRLF.
      sig { params(rows: T::Array[T::Array[T.untyped]]).returns(String) }
      def self.csv(rows)
        rows.map { |row| "#{row.map { |field| csv_field(field.to_s) }.join(',')}\r\n" }.join
      end

      sig { params(text: String).returns(String) }
      def self.csv_field(text) = text.match?(/[",\r\n]/) ? "\"#{text.gsub('"', '""')}\"" : text

      private

      sig { params(statement: Statement, line: Line).returns(T::Array[T.untyped]) }
      def csv_row(statement, line)
        [period, from, to, status, statement.team, line.cost_center, line.cost_center.nil?, line.agent,
         line.spent_by, line.provider, line.model, line.origin_period, statement.adjustment?(line), line.calls,
         line.cost_usd_micros, Money.decimal_usd(line.cost_usd_micros)]
      end
    end
  end
end

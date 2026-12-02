# typed: strict
# frozen_string_literal: true

require "time"
require "sorbet-runtime"

module Fleet
  module Chargeback
    # Raised for a period or date range that does not parse, or is empty.
    class InvalidWindow < ArgumentError; end

    # A chargeback period: one calendar month in UTC, written `YYYY-MM`. Its bounds are
    # ISO8601 strings in the ledger's own format (`2026-10-01T00:00:00Z`), so a window is a
    # plain string comparison on `costs.created_at`, as the quota windows are (design §13).
    class Period < T::Struct
      extend T::Sig

      PATTERN = /\A(\d{4})-(0[1-9]|1[0-2])\z/

      const :year, Integer
      const :month, Integer

      sig { params(text: String).returns(Period) }
      def self.parse(text)
        match = PATTERN.match(text.strip)
        raise InvalidWindow, "#{text.inspect} is not a period (YYYY-MM)" unless match

        new(year: Integer(match[1], 10), month: Integer(match[2], 10))
      end

      # The month an ISO8601 UTC timestamp falls in.
      sig { params(iso: String).returns(Period) }
      def self.of(iso) = parse(iso[0, 7].to_s)

      sig { returns(String) }
      def to_s = format("%<year>04d-%<month>02d", year: year, month: month)

      sig { returns(String) }
      def starts_at = "#{self}-01T00:00:00Z"

      sig { returns(String) }
      def ends_at = self.next.starts_at

      sig { returns(Period) }
      def next
        month == 12 ? Period.new(year: year + 1, month: 1) : Period.new(year: year, month: month + 1)
      end

      sig { returns(Period) }
      def previous
        month == 1 ? Period.new(year: year - 1, month: 12) : Period.new(year: year, month: month - 1)
      end

      # Whether the month is over at `now` (an ISO8601 UTC timestamp).
      sig { params(now: String).returns(T::Boolean) }
      def ended?(now) = now >= ends_at

      sig { returns(Window) }
      def window = Window.new(from: starts_at, to: ends_at)
    end

    # A half-open window [from, to) of ISO8601 UTC timestamps: a period's month, or an
    # arbitrary date range asked for by a report.
    class Window < T::Struct
      extend T::Sig

      DATE = /\A\d{4}-\d{2}-\d{2}\z/

      const :from, String
      const :to, String

      # A range from two dates (`2026-10-01`, the day's start in UTC) or ISO8601 times,
      # normalized to the ledger's UTC format. `to` is exclusive and must come after `from`.
      sig { params(from: String, to: String).returns(Window) }
      def self.parse(from, to)
        window = new(from: bound(from), to: bound(to))
        raise InvalidWindow, "the range is empty: #{from} is not before #{to}" unless window.from < window.to

        window
      end

      sig { params(text: String).returns(String) }
      def self.bound(text)
        value = text.strip
        time = DATE.match?(value) ? Time.iso8601("#{value}T00:00:00Z") : Time.iso8601(value)
        time.utc.iso8601
      rescue ArgumentError
        raise InvalidWindow, "#{text.inspect} is not a date (YYYY-MM-DD) or an ISO8601 time"
      end
    end
  end
end

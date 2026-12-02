# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  # Money is integer micro-USD everywhere it is stored or transported (design §13): one
  # dollar is 1_000_000 micros. Decimal dollars appear only where people write them
  # (agent.yaml `budget.max_usd`, `quotas`, FLEET_PLATFORM_DAILY_USD) and where people
  # read them (UI, CLI, logs). `parse_usd` turns the first into micros exactly, through
  # the value's decimal text and a Rational, never a Float product; `format_usd` renders
  # the second with integer division only.
  module Money
    extend T::Sig

    MICROS_PER_USD = 1_000_000
    MAX_DECIMALS = 6

    # A plain or scientific decimal: digits, an optional fraction, an optional exponent.
    DECIMAL = /\A\d+(?:\.\d+)?(?:[eE][-+]?\d+)?\z/

    # Raised for a dollar amount that is not a non-negative decimal or has more than
    # MAX_DECIMALS decimal places (it would not be a whole number of micros).
    class InvalidAmount < ArgumentError; end

    # Decimal dollars (a YAML number or a string) as exact integer micro-USD. A Float is
    # read through its shortest round-trip text, which is the decimal the author wrote, so
    # `5.1` is 5_100_000 rather than the binary double's 5_099_999.99...
    sig { params(value: T.any(String, Integer, Float)).returns(Integer) }
    def self.parse_usd(value)
      text = value.to_s.strip
      raise InvalidAmount, "#{text.inspect} is not a non-negative decimal amount" unless DECIMAL.match?(text)

      micros = Rational(text) * MICROS_PER_USD
      unless micros.denominator == 1
        raise InvalidAmount, "#{text} has more than #{MAX_DECIMALS} decimal places (the smallest unit is 0.000001 USD)"
      end

      micros.numerator
    end

    # Every decimal-dollar value of `fields` parsed, under its key with `_micros` appended:
    # {"daily_usd" => 25} becomes {"daily_usd_micros" => 25_000_000}.
    sig { params(fields: T::Hash[String, T.untyped]).returns(T::Hash[String, Integer]) }
    def self.micros_fields(fields)
      fields.to_h { |key, usd| ["#{key}_micros", parse_usd(usd)] }
    end

    # The parse failure for `value`, or nil when it parses.
    sig { params(value: T.untyped).returns(T.nilable(String)) }
    def self.usd_error(value)
      return "must be a number" unless value.is_a?(String) || value.is_a?(Integer) || value.is_a?(Float)

      parse_usd(value)
      nil
    rescue InvalidAmount => e
      e.message
    end

    # Micros as dollars with `places` decimals (0..6), rounded half up by integer
    # division: format_usd(1_234_567) is "$1.23", format_usd(1_234_567, places: 4) "$1.2346".
    sig { params(micros: Integer, places: Integer).returns(String) }
    def self.format_usd(micros, places: 2)
      raise ArgumentError, "places must be 0..#{MAX_DECIMALS}" unless places.between?(0, MAX_DECIMALS)

      sign = micros.negative? ? "-" : ""
      step = 10**(MAX_DECIMALS - places)
      units = (micros.abs + (step / 2)) / step
      scale = 10**places
      fraction = places.zero? ? "" : ".#{(units % scale).to_s.rjust(places, '0')}"
      "#{sign}$#{units / scale}#{fraction}"
    end

    # Micros as an exact plain decimal with all six places and no currency sign, for
    # machine-read exports (chargeback CSV): decimal_usd(1_234_567) is "1.234567".
    sig { params(micros: Integer).returns(String) }
    def self.decimal_usd(micros)
      sign = micros.negative? ? "-" : ""
      whole, fraction = micros.abs.divmod(MICROS_PER_USD)
      "#{sign}#{whole}.#{fraction.to_s.rjust(MAX_DECIMALS, '0')}"
    end
  end
end

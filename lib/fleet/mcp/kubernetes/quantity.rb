# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/mcp/kubernetes/resources"

module Fleet
  module MCP
    module Kubernetes
      # Kubernetes resource quantities ("250m", "1.5", "2Gi", "128974848", "1e3", "12345n")
      # as integers: CPU in millicores, memory in bytes. Exact (Rational), never Float;
      # fractions round up, as the scheduler counts a request.
      module Quantity
        extend T::Sig

        PATTERN = /\A([+-]?\d+(?:\.\d+)?)(?:[eE]([+-]?\d+)|(Ki|Mi|Gi|Ti|Pi|Ei|n|u|m|k|M|G|T|P|E))?\z/
        BINARY = T.let({ "Ki" => 1, "Mi" => 2, "Gi" => 3, "Ti" => 4, "Pi" => 5, "Ei" => 6 }.freeze,
                       T::Hash[String, Integer])
        DECIMAL = T.let({ "n" => -9, "u" => -6, "m" => -3, "k" => 3, "M" => 6, "G" => 9, "T" => 12, "P" => 15,
                          "E" => 18 }.freeze, T::Hash[String, Integer])

        sig { params(text: T.untyped).returns(Rational) }
        def self.parse(text)
          match = PATTERN.match(text.to_s.strip)
          raise Error, "invalid quantity #{text.inspect}" if match.nil?

          number = Rational(T.must(match[1]))
          exponent = match[2]
          suffix = match[3]
          return number * pow10(Integer(exponent)) unless exponent.nil?
          return number if suffix.nil?

          binary = BINARY[suffix]
          binary.nil? ? number * pow10(DECIMAL.fetch(suffix)) : number * Integer(1024**binary)
        end

        sig { params(exponent: Integer).returns(Rational) }
        def self.pow10(exponent)
          power = Integer(10**exponent.abs)
          exponent.negative? ? Rational(1, power) : Rational(power, 1)
        end

        sig { params(text: T.untyped).returns(Integer) }
        def self.millicores(text)
          (parse(text) * 1000).ceil
        end

        sig { params(text: T.untyped).returns(Integer) }
        def self.bytes(text)
          parse(text).ceil
        end

        sig { params(bytes: Integer).returns(Integer) }
        def self.mebibytes(bytes)
          Rational(bytes, 1024 * 1024).ceil
        end

        # `part` of `whole` as a whole percentage, rounded down; 0 when the whole is 0.
        sig { params(part: Integer, whole: Integer).returns(Integer) }
        def self.percent(part, whole)
          whole.zero? ? 0 : (part * 100) / whole
        end
      end
    end
  end
end

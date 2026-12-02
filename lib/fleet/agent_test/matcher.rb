# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"

module Fleet
  module AgentTest
    # Argument matching shared by tool fixtures and call assertions: `arguments` is a deep
    # subset (every expected key present with an equal value; nested mappings recurse) and
    # each pattern must match the argument's string form (JSON for non-strings).
    module Matcher
      extend T::Sig

      sig do
        params(arguments: T::Hash[String, T.untyped], patterns: T::Hash[String, Regexp],
               actual: T::Hash[String, T.untyped]).returns(T::Boolean)
      end
      def self.match?(arguments, patterns, actual)
        subset?(arguments, actual) && patterns.all? { |key, re| actual.key?(key) && re.match?(text(actual[key])) }
      end

      sig { params(expected: T.untyped, actual: T.untyped).returns(T::Boolean) }
      def self.subset?(expected, actual)
        return expected == actual unless expected.is_a?(Hash)
        return false unless actual.is_a?(Hash)

        expected.all? { |key, value| actual.key?(key) && subset?(value, actual[key]) }
      end

      sig { params(value: T.untyped).returns(String) }
      def self.text(value)
        value.is_a?(String) ? value : JSON.generate(value)
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/redaction"

module Fleet
  module Telemetry
    # What a Fleet span may carry. Keys must sit under one of PREFIXES (GenAI and MCP
    # semantic conventions, HTTP, Fleet's own); values are integers, booleans, strings of
    # at most MAX_STRING characters, or arrays of strings. Floats are dropped (money and
    # durations are integer micros and milliseconds), as are nils and anything else.
    # Strings go through Fleet::Redaction, and so do keys: a key that names a secret never
    # reaches the exporter. No span ever carries arguments, tool output, prompts or model
    # text; these checks are the backstop for that rule.
    module Attributes
      extend T::Sig

      Map = T.type_alias { T::Hash[String, T.untyped] }

      PREFIXES = %w[gen_ai. mcp. fleet. http. url. server. error.].freeze
      KEY = /\A[a-z][a-z0-9_]*(?:\.[a-z0-9_]+)+\z/
      MAX_STRING = 256

      sig { params(attributes: Map).returns(T::Hash[String, T.untyped]) }
      def self.clean(attributes)
        attributes.each_with_object({}) do |(key, value), out|
          next unless allowed_key?(key)

          cleaned = value(value)
          out[key] = cleaned unless cleaned.nil?
        end
      end

      sig { params(key: String).returns(T::Boolean) }
      def self.allowed_key?(key)
        key.match?(KEY) && PREFIXES.any? { |prefix| key.start_with?(prefix) } && !Redaction.secret_key?(key)
      end

      sig { params(value: T.untyped).returns(T.untyped) }
      def self.value(value)
        case value
        when Integer, true, false then value
        when String then string(value)
        when Array
          strings = value.grep(String).map { |s| string(s) }
          strings.empty? ? nil : strings
        end
      end

      sig { params(value: String).returns(String) }
      def self.string(value)
        Redaction.secret_value?(value) ? Redaction::REDACTED : value[0, MAX_STRING].to_s
      end
    end
  end
end

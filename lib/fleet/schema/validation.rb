# typed: strict
# frozen_string_literal: true

require "json-schema"
require "sorbet-runtime"

module Fleet
  module Schema
    # One schema violation with a JSON-pointer style path ("#/spec/budget/max_usd").
    class SchemaError < T::Struct
      extend T::Sig

      const :path, String
      const :message, String

      sig { returns(String) }
      def to_s
        "#{path}: #{message}"
      end
    end

    # Thin wrapper over the json-schema gem that returns errors with stable paths and
    # without the per-validation schema UUID noise in messages.
    module Validation
      extend T::Sig

      sig { params(schema: T::Hash[String, T.untyped], data: T.untyped).returns(T::Array[SchemaError]) }
      def self.errors(schema, data)
        raw = JSON::Validator.fully_validate(schema, data, errors_as_objects: true)
        errors = raw.map { |e| SchemaError.new(path: e[:fragment].to_s, message: clean(e[:message].to_s)) }
        errors.sort_by { |e| [e.path, e.message] }
      end

      sig { params(message: String).returns(String) }
      def self.clean(message)
        message.sub(/ in schema \S+\z/, "")
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/sdk/tool"

module Fleet
  module SDK
    class Error < StandardError; end

    class SchemaError < Error; end

    # Derives a JSON Schema from the Sorbet sig on a tool's `call` method:
    #   String => string, Integer => integer, Float => number, T::Boolean => boolean,
    #   T.nilable(X) => X or null, T::Array[X] => array of X, T::Hash[String, X] => object.
    # Required properties are the keyword parameters without defaults.
    module Schema
      extend T::Sig

      SCALARS = T.let({ String => "string", Integer => "integer", Float => "number", NilClass => "null" }.freeze,
                      T::Hash[T::Module[T.anything], String])

      sig { params(klass: T.class_of(Tool)).returns(T::Hash[String, T.untyped]) }
      def self.input_schema(klass)
        signature = T::Utils.signature_for_method(klass.instance_method(:call))
        raise SchemaError, "#{klass.name}#call has no Sorbet sig" if signature.nil?
        raise SchemaError, "#{klass.name}#call must take keyword arguments only" if signature.arg_count.positive?

        properties = signature.kwarg_types.to_h do |name, type|
          [name.to_s, type_to_schema(type, "#{klass.name}#call(#{name})")]
        end
        schema = { "type" => "object", "properties" => properties }
        required = signature.req_kwarg_names.map(&:to_s)
        schema["required"] = required unless required.empty?
        schema
      end

      sig { params(type: T::Types::Base, where: String).returns(T::Hash[String, T.untyped]) }
      def self.type_to_schema(type, where)
        case type
        when T::Types::Simple then simple_schema(type.raw_type, where)
        when T::Types::Union then union_schema(type, where)
        when T::Types::TypedArray then { "type" => "array", "items" => type_to_schema(type.type, where) }
        when T::Types::TypedHash then hash_schema(type, where)
        else raise SchemaError, "#{where}: unsupported type #{type.name}"
        end
      end

      sig { params(raw: T::Module[T.anything], where: String).returns(T::Hash[String, T.untyped]) }
      def self.simple_schema(raw, where)
        kind = SCALARS[raw]
        raise SchemaError, "#{where}: unsupported type #{raw}" if kind.nil?

        { "type" => kind }
      end

      sig { params(type: T::Types::Union, where: String).returns(T::Hash[String, T.untyped]) }
      def self.union_schema(type, where)
        rest = type.types.reject { |m| raw_type_of(m) == NilClass }
        nullable = rest.size < type.types.size
        schema = if rest.map { |m| raw_type_of(m) }.sort_by(&:to_s) == [FalseClass, TrueClass]
                   { "type" => "boolean" }
                 elsif rest.size == 1
                   type_to_schema(T.must(rest.first), where)
                 else
                   { "anyOf" => rest.map { |m| type_to_schema(m, where) } }
                 end
        nullable ? nullable_schema(schema) : schema
      end

      sig { params(type: T::Types::Base).returns(T.nilable(T::Module[T.anything])) }
      def self.raw_type_of(type)
        type.is_a?(T::Types::Simple) ? type.raw_type : nil
      end

      sig { params(schema: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def self.nullable_schema(schema)
        if schema["type"].is_a?(String)
          schema.merge("type" => [schema["type"], "null"])
        elsif schema.key?("anyOf")
          schema.merge("anyOf" => schema["anyOf"] + [{ "type" => "null" }])
        else
          { "anyOf" => [schema, { "type" => "null" }] }
        end
      end

      sig { params(type: T::Types::TypedHash, where: String).returns(T::Hash[String, T.untyped]) }
      def self.hash_schema(type, where)
        keys = type.keys
        unless keys.is_a?(T::Types::Simple) && [String, Symbol].include?(keys.raw_type)
          raise SchemaError, "#{where}: hash keys must be String or Symbol"
        end

        schema = { "type" => "object" }
        values = type.values
        schema["additionalProperties"] = type_to_schema(values, where) unless values.is_a?(T::Types::Untyped)
        schema
      end
    end
  end
end

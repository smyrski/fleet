# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  # Base class for Ruby scripts exposed as MCP tools (design §9.4, ADR-0003).
  #
  #   class DeployWindow < Fleet::Tool
  #     extend T::Sig
  #     description "Return the deploy freeze status for a service."
  #     timeout "30s"
  #     credentials ["kubernetes"]
  #
  #     sig { params(service: String, at: T.nilable(String)).returns(T::Hash[Symbol, T.untyped]) }
  #     def call(service:, at: nil) = ...
  #   end
  #
  # The tool name is the snake_case class name; the input schema comes from the Sorbet sig
  # on `call` (see Fleet::SDK.introspect). Every parameter must be a keyword argument.
  class Tool
    extend T::Sig
    extend T::Helpers

    abstract!

    DURATION = /\A(\d+)(ms|s|m|h)\z/
    UNITS = T.let({ "ms" => 0.001, "s" => 1.0, "m" => 60.0, "h" => 3600.0 }.freeze, T::Hash[String, Float])

    class << self
      extend T::Sig

      sig { params(subclass: T.class_of(Tool)).void }
      def inherited(subclass)
        super
        Tool.registry << subclass
      end

      sig { returns(T::Array[T.class_of(Tool)]) }
      def registry
        @registry ||= T.let([], T.nilable(T::Array[T.class_of(Tool)]))
      end

      sig { params(value: T.nilable(String)).returns(String) }
      def description(value = nil)
        @description = T.let(@description, T.nilable(String))
        @description = value unless value.nil?
        @description.to_s
      end

      sig { params(value: T.nilable(String)).returns(T.nilable(String)) }
      def timeout(value = nil)
        @timeout = T.let(@timeout, T.nilable(String))
        unless value.nil?
          raise ArgumentError, "invalid duration #{value.inspect}; expected e.g. \"30s\"" unless DURATION.match?(value)

          @timeout = value
        end
        @timeout
      end

      sig { params(value: T.nilable(T::Array[String])).returns(T::Array[String]) }
      def credentials(value = nil)
        @credentials = T.let(@credentials, T.nilable(T::Array[String]))
        @credentials = value unless value.nil?
        @credentials || []
      end

      # "DeployWindow" => "deploy_window"; a nested name keeps only the last segment.
      sig { returns(String) }
      def tool_name
        base = name.to_s.split("::").last.to_s
        base.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      end

      sig { params(value: String).returns(Float) }
      def parse_duration(value)
        match = DURATION.match(value)
        raise ArgumentError, "invalid duration #{value.inspect}" if match.nil?

        T.must(match[1]).to_i * T.must(UNITS[T.must(match[2])])
      end
    end
  end
end

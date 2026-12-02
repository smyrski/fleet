# typed: false
# frozen_string_literal: true

require "fleet/sdk"

# Tool classes exercising the corners of Sorbet sig to JSON Schema conversion.
module EdgeTools
  class FloatyTool < Fleet::Tool
    extend T::Sig

    description "floaty"

    sig do
      params(ratio: Float, counts: T::Hash[Symbol, Integer], ids: T.nilable(T::Array[Integer]),
             extra: T::Hash[String, T.untyped]).returns(String)
    end
    def call(ratio:, counts:, ids: nil, extra: {}) = "#{ratio}#{counts}#{ids}#{extra}"
  end

  class UnionTool < Fleet::Tool
    extend T::Sig

    sig do
      params(either: T.any(Integer, String), maybe_flag: T.nilable(T::Boolean),
             maybe_either: T.nilable(T.any(Integer, String)),
             maybe_map: T.nilable(T::Hash[String, String])).returns(T.untyped)
    end
    def call(either:, maybe_flag: nil, maybe_either: nil, maybe_map: nil) = nil
  end

  class EmptyTool < Fleet::Tool
    extend T::Sig

    sig { returns(String) }
    def call = "x"
  end

  class UntypedTool < Fleet::Tool
    extend T::Sig

    sig { params(value: T.untyped).returns(String) }
    def call(value:) = value.to_s
  end

  class PositionalTool < Fleet::Tool
    extend T::Sig

    sig { params(value: String).returns(String) }
    def call(value) = value
  end

  class NoSigTool < Fleet::Tool
    def call(value:) = value
  end

  class SymbolTool < Fleet::Tool
    extend T::Sig

    sig { params(value: Symbol).returns(String) }
    def call(value:) = value.to_s
  end

  class BadKeysTool < Fleet::Tool
    extend T::Sig

    sig { params(value: T::Hash[Integer, String]).returns(String) }
    def call(value:) = value.to_s
  end

  class ProcTool < Fleet::Tool
    extend T::Sig

    sig { params(value: T.proc.void).returns(String) }
    def call(value:) = value.to_s
  end

  module Outer
    class HTTPFetchTool < Fleet::Tool
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "fleet/sdk"

# Exposed to the hello agent as `scripts__greet`.
class Greet < Fleet::Tool
  extend T::Sig

  description "Greet someone by name."

  sig { params(name: String).returns(T::Hash[Symbol, T.untyped]) }
  def call(name:)
    { greeting: "Hello, #{name}!" }
  end
end

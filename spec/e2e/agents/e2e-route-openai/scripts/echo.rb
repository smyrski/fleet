# typed: strict
# frozen_string_literal: true

require "fleet/sdk"

# Exposed to the e2e agent as `scripts__echo`: returns its input, so specs can assert that a
# tool call went through the sandbox and came back as a tool result in the transcript.
class Echo < Fleet::Tool
  extend T::Sig

  description "Echo the given text back, upper-cased, with its length."

  sig { params(text: String).returns(T::Hash[Symbol, T.untyped]) }
  def call(text:)
    { echo: text.upcase, length: text.length }
  end
end

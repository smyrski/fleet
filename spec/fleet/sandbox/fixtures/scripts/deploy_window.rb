# typed: strict
# frozen_string_literal: true

require "fleet/sdk"

# Example Ruby script shipped by an agent bundle (design §9.4).
class DeployWindow < Fleet::Tool
  extend T::Sig

  description "Return the deploy freeze status for a service."
  timeout "10s"
  credentials ["kubernetes"]

  sig do
    params(service: String, at_time: T.nilable(String), window_hours: Integer, strict: T::Boolean,
           tags: T::Array[String]).returns(T::Hash[Symbol, T.untyped])
  end
  def call(service:, at_time: nil, window_hours: 2, strict: false, tags: [])
    raise ArgumentError, "service required" if service.empty?

    { service: service, at: at_time, frozen: service.start_with?("pay") && strict, window_hours: window_hours,
      tags: tags }
  end
end

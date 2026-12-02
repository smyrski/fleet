# typed: false
# frozen_string_literal: true

# Verifying doubles that satisfy sorbet-runtime's `is_a?` checks in sigs and T::Struct
# fields, so collaborators (Temporal client, Vault, backends) can be instance_doubles.
module Doubles
  def typed_double(klass, **stubs)
    double = instance_double(klass, **stubs)
    allow(double).to receive(:is_a?) { |other| (klass <= other) == true }
    double
  end
end

RSpec.configure do |config|
  config.include Doubles
end

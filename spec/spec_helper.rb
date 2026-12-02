# typed: false
# frozen_string_literal: true

require "simplecov"
SimpleCov.start do
  enable_coverage :branch
  minimum_coverage line: 100, branch: 100
  skip "/spec/"
  skip "/spike/"
  skip "/vendor/"
  skip "/config/"
  skip "/db/"
  cover "{lib,app}/**/*.rb"
end

require "sorbet-runtime"
require "webmock/rspec"

# Runtime sig checks stay on in specs, but an RSpec verifying double standing in for a
# typed collaborator (a Temporal client, a store) is accepted where that type is expected.
T::Configuration.call_validation_error_handler = lambda do |_signature, opts|
  raise TypeError, opts[:pretty_message] unless opts[:value].is_a?(RSpec::Mocks::TestDouble)
end

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

# `fleet validate` shells out to the OpenAPPA CLI; specs always get the stub, never a real
# `appa` that happens to be on the developer's PATH.
ENV["FLEET_APPA_BIN"] = File.expand_path("support/bin/appa", __dir__)
ENV.delete("FLEET_REQUIRE_APPA")

require "support/doubles"

RSpec.configure do |config|
  config.expect_with(:rspec) { |c| c.syntax = :expect }
  config.order = :random
  # End-to-end specs need the stack from spec/e2e/e2e_helper.rb; `rake e2e` runs them.
  config.filter_run_excluding :e2e
  Kernel.srand config.seed
end

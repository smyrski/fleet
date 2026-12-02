# typed: false
# frozen_string_literal: true

require "rails_helper"

# The test process must never read .env: it holds real provider keys on developer machines.
# dotenv 3 hooks into Rails as soon as Bundler requires it at boot, so Bundler must not.
RSpec.describe "The test boot" do # rubocop:disable RSpec/DescribeClass -- a property of the process, not a class
  it "does not let Bundler require dotenv, whose Rails hook would load .env into every spec" do
    dependency = Bundler.definition.dependencies.find { |d| d.name == "dotenv" }
    expect(dependency.autorequire).to eq([])
  end
end

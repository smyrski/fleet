# typed: false
# frozen_string_literal: true

# Entry point of the end-to-end suite (docs/e2e.md), loaded by `.rspec-e2e` instead of
# spec_helper: no SimpleCov (e2e is not part of the coverage gate) and no WebMock (the
# suite makes real HTTP calls). Run it with `bundle exec rake e2e`.
#
# Before the first example the harness brings up compose.e2e.yaml with podman, migrates
# Postgres, and starts the Rails server and the brain and control workers as real
# processes; after the last example it stops them and removes the containers.

$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))

require "sorbet-runtime"
require "temporalio/client"
require_relative "support/stack"
require_relative "support/clients"
require_relative "support/helpers"
require_relative "support/dev_fleet"

RSpec.configure do |config|
  config.expect_with(:rspec) { |c| c.syntax = :expect }
  config.filter_run_when_matching :focus
  config.order = :defined # specs share one stack; keep runs readable in the logs

  config.include E2E::Helpers, :e2e
  config.define_derived_metadata(file_path: %r{/spec/e2e/}) { |meta| meta[:e2e] = true }

  stack_up = false
  config.before(:suite) do
    # A file tagged `stack: false` (spec/e2e/dev_fleet_spec.rb) brings up its own services;
    # when only such files run, the shared stack is not started.
    next unless RSpec.world.example_groups.any? { |group| group.metadata[:stack] != false }

    stack = E2E::Stack.instance
    stack_up = true
    begin
      stack.up!
    rescue StandardError
      warn stack.log_tail
      stack.down!
      raise
    end
    # The spec process reads the registry through the same ActiveRecord models the
    # processes write with: boot Rails in env `e2e` against this run's Postgres.
    ENV["RAILS_ENV"] = "e2e"
    ENV["DATABASE_URL"] = stack.database_url
    ENV["SECRET_KEY_BASE"] = stack.process_env.fetch("SECRET_KEY_BASE")
    # Enough connections for the threads spec/e2e/team_quotas_spec.rb races on the ledger.
    ENV["RAILS_MAX_THREADS"] = "16"
    require_relative "../../config/environment"
  end

  config.after(:suite) do
    E2E::Stack.instance.down! if stack_up
    E2E::DevFleet.stop!
  end

  config.after(:each, :e2e) do |example|
    close_e2e_connections
    warn "\n#{E2E::Stack.instance.log_tail}" if example.exception && stack_up
  end
end

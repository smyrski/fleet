# typed: false
# frozen_string_literal: true

require "fleet/agent_test"
require "fleet/cli/test"
require "fleet/controller"
require_relative "agent_fixture"

# A Temporal dev server of its own for `fleet test` specs. The runner polls the "brain"
# and "control" queues with its own workers, so it must not share a server with
# TemporalHarness, whose fake workers poll the same queues. Started lazily, shut down at exit.
module AgentTestEnv
  module_function

  def env
    @env ||= begin
      environment = Fleet::CLI::Test.start_local
      at_exit { environment.shutdown }
      environment
    end
  end

  # The address of that server, for `--temporal`.
  def address
    env.client.connection.target_host
  end

  # An in-process fake LLM shared by the specs; each run loads its case's script.
  def model
    @model ||= begin
      fake = Fleet::AgentTest::FakeModel.start
      at_exit { fake.stop }
      fake
    end
  end

  # Runs the block with the brain's providers pointed at the in-process fake LLM and
  # WebMock letting those localhost calls through.
  def routed(plan = example_plan, &)
    WebMock.disable_net_connect!(allow_localhost: true)
    model.route(plan, &)
  ensure
    WebMock.disable_net_connect!
  end

  # The example agent's RunPlan, as `fleet test` builds it.
  def example_plan
    @example_plan ||= begin
      catalog = Fleet::Controller::Catalog.load(nil)
      manifest = Fleet::Schema::AgentManifest.load(AgentFixture::EXAMPLE_DIR)
      Fleet::Controller::Resolver.resolve(manifest, catalog)
    end
  end
end

# typed: false
# frozen_string_literal: true

require "logger"
require "fleet/workflows"

# The runner's Temporal paths are covered by agent_run_workflow_subagents_spec.rb; this covers
# the stops that are hard to stage on a server: a child already gone and a child that
# closed before the cancel signal reached it.
RSpec.describe Fleet::Workflows::SubagentRunner do
  let(:runner) do
    described_class.new(subagents: instance_double(Fleet::Workflows::Subagents), activity: ->(_name, _payload) { {} })
  end
  let(:handle) { instance_double(Temporalio::Workflow::ChildWorkflowHandle) }
  let(:canceled) { [] }

  before do
    child = described_class::Child.new(handle: handle, cancel: -> { canceled << "run_a" })
    runner.instance_variable_get(:@children)["run_a"] = child
  end

  it "skips children it no longer holds and logs a cancel signal a closed child did not take" do
    logger = instance_spy(Logger)
    allow(Temporalio::Workflow).to receive(:logger).and_return(logger)
    allow(handle).to receive(:signal).with("cancel").and_raise(Temporalio::Error, "workflow closed")
    runner.run(Fleet::Workflows::Commands::CancelSubagents.new(run_ids: %w[run_gone run_a]))
    expect(logger).to have_received(:warn).with("subagent run_a did not take the cancel signal: workflow closed")
    expect(canceled).to be_empty
  end

  it "cancels a child through its cancellation when the stop is hard" do
    runner.run(Fleet::Workflows::Commands::CancelSubagents.new(run_ids: ["run_a"], hard: true))
    expect(canceled).to eq(["run_a"])
  end
end

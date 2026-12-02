# typed: false
# frozen_string_literal: true

# A traced AgentRunWorkflow on the local Temporal dev server: the TracingInterceptor's client
# and workflow spans, and Fleet's turn and wait spans timed in workflow time.

require "spec_helper"
require "fleet/workflows"
require "support/telemetry_helpers"
require_relative "../../support/temporal_harness"

RSpec.describe Fleet::Telemetry::WorkflowTrace do
  include LoopHelpers
  include TelemetryHelpers

  before { WorkflowFakes::Script.reset! }

  let(:queue) { "brain-traced-#{SecureRandom.hex(4)}" }
  let(:plan) { loop_plan(approvals: Fleet::Contracts::ApprovalSpec.new(timeout_seconds: 1)) }

  let(:traced_client) do
    base = TemporalHarness.client
    Temporalio::Client.new(connection: base.connection, namespace: base.namespace,
                           interceptors: Fleet::Telemetry.temporal_interceptors)
  end
  # Runs the workflow to its result: started by `client`, executed by a worker on `worker_client`.
  let(:run_workflow) do
    lambda do |client, worker_client = client|
      worker = Temporalio::Worker.new(client: worker_client, task_queue: queue,
                                      workflows: [Fleet::Workflows::AgentRunWorkflow])
      input = Factories.run_input(plan: plan)
      worker.run do
        client.start_workflow(Fleet::Workflows::AgentRunWorkflow, input.to_h, id: "trace-#{SecureRandom.hex(4)}",
                                                                              task_queue: queue).result
      end
    end
  end

  it "makes a span per turn and per wait under the workflow span, with the activities inside the turns" do
    WorkflowFakes::Script.llm = [llm_out([tc("d", "k8s__delete", { "pod" => "p" })]).to_h,
                                 llm_out([TemporalHarness.finish_call]).to_h]
    expect(run_workflow.call(traced_client)).to include("status" => "succeeded")

    workflow = span_named("RunWorkflow:AgentRunWorkflow")
    turns = spans.select { |s| s.name == "fleet.turn" }.sort_by(&:start_timestamp)
    wait = span_named("fleet.wait")
    expect(spans.map(&:trace_id).uniq).to eq([span_named("StartWorkflow:AgentRunWorkflow").trace_id])
    expect(turns.map { |t| t.attributes["fleet.turn"] }).to eq([1, 2])
    expect(turns.map(&:parent_span_id).uniq).to eq([workflow.span_id])
    expect(turns.first.attributes["fleet.run_id"]).to eq("run_1")
    expect(wait.attributes).to include("fleet.wait.reason" => "approval", "fleet.wait.timed_out" => true)
    expect(wait.parent_span_id).to eq(turns.first.span_id)
    expect(wait.end_timestamp - wait.start_timestamp).to be >= 900_000_000 # the 1s approval timeout, in ns
    llm_starts = spans.select { |s| s.name == "StartActivity:llm.complete" }
    expect(llm_starts.map(&:parent_span_id)).to match_array(turns.map(&:span_id))
    sandbox_start = span_named("StartActivity:sandbox.start")
    expect(sandbox_start.parent_span_id).to eq(workflow.span_id)
  end

  it "makes no workflow spans when the start was not traced" do
    WorkflowFakes::Script.llm = [llm_out([TemporalHarness.finish_call]).to_h]
    expect(run_workflow.call(TemporalHarness.client, traced_client)).to include("status" => "succeeded")
    expect(spans).to eq([])
  end
end

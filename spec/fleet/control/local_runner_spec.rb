# typed: false
# frozen_string_literal: true

require "stringio"
require "fleet/control/local_runner"
require "support/factories"

RSpec.describe Fleet::Control::LocalRunner do # rubocop:disable RSpec/MultipleMemoizedHelpers
  subject(:runner) do
    described_class.new(client: client, store: store, config: config, out: out,
                        worker_factories: { brain: lambda { |c, s|
                          built << [:brain, c, s]
                          brain_worker
                        } })
  end

  let(:client) { typed_double(Temporalio::Client, namespace: "default") }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:config) { Fleet::Control::Config.new }
  let(:out) { StringIO.new }
  let(:built) { [] }
  let(:brain_worker) { instance_double(Temporalio::Worker, task_queue: "brain") }
  let(:control_worker) { instance_double(Temporalio::Worker, task_queue: "control") }
  let(:run_input) { Factories.run_input }
  let(:handle) { typed_double(Temporalio::Client::WorkflowHandle, id: "agent:payments/k8s-alert-triage:api:evt_1") }
  let(:sandboxes) { instance_double(Fleet::Control::Sandbox::LocalBackend, stop_run: nil) }
  let(:outcome) { Fleet::Contracts::RunOutcome.new(status: "succeeded", summary: "all good", turns: 2, tool_calls: 1, spend_usd_micros: 500_000) }

  before do
    allow(Fleet::Control::Worker).to receive(:build).and_return(control_worker)
    allow(Temporalio::Worker).to receive(:run_all) { |*_workers, &block| block.call }
    allow(client).to receive(:start_workflow).and_return(handle)
    allow(Fleet::Control::Sandbox::LocalBackend).to receive(:new).and_call_original
    allow(Fleet::Control::Sandbox::LocalBackend).to receive(:new)
      .with(root: config.sandbox_root, sandbox_bin: config.sandbox_bin).and_return(sandboxes)
  end

  it "runs the workers, starts AgentRunWorkflow on brain, streams status, and returns the outcome" do
    allow(handle).to receive(:result) do
      sleep(0.05)
      outcome.to_h
    end
    allow(handle).to receive(:query).with("status").and_return({ "phase" => "running", "turn" => 1 })
    runner.poll_interval = 0.01
    expect(runner.run(run_input).to_h).to eq(outcome.to_h)
    # The row names the workflow and namespace so a reaper on a shared registry can probe it.
    expect(store.get_run("run_1").to_h).to include("status" => "pending",
                                                   "workflow_id" => "agent:payments/k8s-alert-triage:api:evt_1",
                                                   "workflow_namespace" => "default")
    expect(Temporalio::Worker).to have_received(:run_all).with(control_worker, brain_worker)
    expect(built).to eq([[:brain, client, store]])
    expect(Fleet::Control::Worker).to have_received(:build).with(client: client, components: kind_of(Fleet::Control::Components))
    expect(client).to have_received(:start_workflow).with("AgentRunWorkflow", run_input.to_h,
                                                          id: "agent:payments/k8s-alert-triage:api:evt_1",
                                                          task_queue: "brain", memo: { "run_id" => "run_1" })
    expect(out.string).to include("started agent:payments/k8s-alert-triage:api:evt_1 (run run_1) on brain")
      .and include('status: {"phase":"running","turn":1}')
      .and include("finished: succeeded (2 turns, 1 tool calls, $0.5000)")
      .and include("all good")
  end

  it "tolerates status queries that fail and string status values" do
    allow(handle).to receive(:result) do
      sleep(0.05)
      outcome.to_h.merge("summary" => "")
    end
    allow(handle).to receive(:query).and_raise(Temporalio::Error::WorkflowQueryFailedError.new("not yet"))
    runner.poll_interval = 0.01
    runner.run(run_input)
    expect(out.string).to include("status: unavailable (WorkflowQueryFailedError)")
    expect(out.string).not_to include("all good")
  end

  it "prints string statuses as they are" do
    allow(handle).to receive(:result) do
      sleep(0.05)
      outcome.to_h
    end
    allow(handle).to receive(:query).and_return("waiting_human")
    runner.poll_interval = 0.01
    runner.run(run_input)
    expect(out.string).to include("status: waiting_human")
  end

  it "builds only the control worker when no factories are given" do
    allow(handle).to receive(:result).and_return(outcome.to_h)
    plain = described_class.new(client: client, store: store, config: config, out: out)
    plain.run(run_input)
    expect(Temporalio::Worker).to have_received(:run_all).with(control_worker)
  end

  it "stops the run's local sandbox on the way out, even when the run raises" do
    allow(handle).to receive(:result).and_return(outcome.to_h)
    runner.run(run_input)
    expect(sandboxes).to have_received(:stop_run).with("run_1").once
    allow(client).to receive(:start_workflow).and_raise(Interrupt) # Ctrl-C
    expect { runner.run(run_input) }.to raise_error(Interrupt)
    expect(sandboxes).to have_received(:stop_run).with("run_1").twice
  end

  it "leaves sandboxes to their backend outside local mode" do
    allow(handle).to receive(:result).and_return(outcome.to_h)
    kubernetes = Fleet::Control::Config.new(sandbox_mode: "kubernetes")
    kube = described_class.new(client: client, store: store, config: kubernetes, out: out)
    kube.run(run_input)
    expect(sandboxes).not_to have_received(:stop_run)
  end

  it "derives the workflow id from the agent and dedupe key" do
    expect(runner.workflow_id(run_input)).to eq("agent:payments/k8s-alert-triage:api:evt_1")
  end
end

# typed: false
# frozen_string_literal: true

require "fleet/control/workflow_probe"

RSpec.describe Fleet::Control::WorkflowProbe do
  subject(:probe) { described_class.new(client: client) }

  let(:connection) { instance_double(Temporalio::Client::Connection) }
  let(:service) { instance_double(Temporalio::Client::Connection::WorkflowService) }
  let(:converter) { Temporalio::Converters::DataConverter.default }
  let(:client) do
    instance_double(Temporalio::Client, namespace: "default", connection: connection, workflow_service: service,
                                        data_converter: converter)
  end
  let(:handle) { instance_double(Temporalio::Client::WorkflowHandle) }
  let(:status) { Temporalio::Client::WorkflowExecutionStatus }

  before { allow(client).to receive(:workflow_handle).with("wf").and_return(handle) }

  define_method(:described) do |execution_status, memo, on: handle|
    description = instance_double(Temporalio::Client::WorkflowExecution::Description, status: execution_status,
                                                                                      memo: memo)
    allow(on).to receive(:describe).and_return(description)
  end

  define_method(:rpc_error) do |code|
    Temporalio::Error::RPCError.new("rpc", code: code, raw_grpc_status: nil)
  end

  it "reports a running execution and the run that owns it" do
    described(status::RUNNING, { "run_id" => "run_1" })
    expect(probe.state("wf").to_h).to eq("status" => "running", "run_id" => "run_1")
    expect(probe.state("wf", namespace: "default").to_h).to eq("status" => "running", "run_id" => "run_1")
  end

  it "reports a closed execution, with no owner when the memo is missing or not a string" do
    described(status::COMPLETED, nil)
    expect(probe.state("wf").to_h).to eq("status" => "closed", "closed_as" => "completed")
    described(status::TERMINATED, { "run_id" => 7 })
    expect(probe.state("wf").to_h).to eq("status" => "closed", "closed_as" => "terminated")
    described(99, nil) # a status this SDK has no name for
    expect(probe.state("wf").to_h).to eq("status" => "closed", "closed_as" => "99")
  end

  it "reports a workflow Temporal does not know as missing" do
    allow(handle).to receive(:describe).and_raise(rpc_error(Temporalio::Error::RPCError::Code::NOT_FOUND))
    expect(probe.state("wf").to_h).to eq("status" => "missing")
  end

  it "raises any other RPC error so an unreachable Temporal never reads as no workflow" do
    allow(handle).to receive(:describe).and_raise(rpc_error(Temporalio::Error::RPCError::Code::UNAVAILABLE))
    expect { probe.state("wf") }.to raise_error(Temporalio::Error::RPCError, "rpc")
  end

  describe "another namespace" do
    let(:other) { instance_double(Temporalio::Client) }
    let(:other_handle) { instance_double(Temporalio::Client::WorkflowHandle) }

    before do
      allow(service).to receive(:describe_namespace)
      allow(Temporalio::Client).to receive(:new).and_return(other)
      allow(other).to receive(:workflow_handle).with("wf").and_return(other_handle)
    end

    it "asks that namespace on the same connection, checking it exists only once" do
      described(status::RUNNING, { "run_id" => "run_t" }, on: other_handle)
      2.times do
        expect(probe.state("wf", namespace: "fleet-test").to_h).to eq("status" => "running", "run_id" => "run_t")
      end
      expect(Temporalio::Client).to have_received(:new)
        .with(connection: connection, namespace: "fleet-test", data_converter: converter).once
      expect(service).to have_received(:describe_namespace).once do |request|
        expect(request.namespace).to eq("fleet-test")
      end
      expect(client).not_to have_received(:workflow_handle)
    end

    it "reports a workflow in a namespace the server does not have as unknown, not missing" do
      allow(service).to receive(:describe_namespace)
        .and_raise(rpc_error(Temporalio::Error::RPCError::Code::NOT_FOUND))
      expect(probe.state("wf", namespace: "fleet-test-ephemeral-1").to_h).to eq("status" => "unknown")
      expect(Temporalio::Client).not_to have_received(:new)
    end

    it "raises when the namespace cannot be checked" do
      allow(service).to receive(:describe_namespace)
        .and_raise(rpc_error(Temporalio::Error::RPCError::Code::PERMISSION_DENIED))
      expect { probe.state("wf", namespace: "fleet-test") }.to raise_error(Temporalio::Error::RPCError, "rpc")
    end
  end
end

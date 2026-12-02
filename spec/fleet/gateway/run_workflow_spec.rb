# typed: false
# frozen_string_literal: true

require "fleet/gateway/run_workflow"
require "support/factories"

RSpec.describe Fleet::Gateway::RunWorkflow do
  define_method(:refusal) do |started: false, **row|
    run = Factories.run_record(workflow_id: "agent:payments/x:k", workflow_namespace: "default", **row)
    described_class.refusal(run, namespace: "default", started: started)
  end

  it "admits an active run whose row names a workflow in the launcher's namespace" do
    expect(refusal).to be_nil
    expect(refusal(workflow_namespace: nil)).to be_nil
    expect(refusal(status: "waiting_approval", started: true)).to be_nil
    expect(refusal(status: "pending")).to be_nil
  end

  it "refuses a row without a workflow, in another namespace, finished, or still pending when it must have started" do
    expect(refusal(workflow_id: nil)).to eq("run run_1 has no workflow")
    expect(refusal(workflow_namespace: "fleet-test"))
      .to eq("run run_1 runs in Temporal namespace fleet-test, not default")
    expect(refusal(status: "canceled")).to eq("run run_1 is canceled")
    expect(refusal(status: "pending", started: true)).to eq("run run_1 has not started its workflow")
  end
end

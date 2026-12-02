# typed: false
# frozen_string_literal: true

require "fleet/gateway/launcher"
require "support/factories"

RSpec.describe Fleet::Gateway::Launcher do
  subject(:launcher) { described_class.new(client: client, task_queue: "brain", bundle_root: "/bundles") }

  let(:client) { instance_double(Temporalio::Client) }
  let(:handle) { instance_double(Temporalio::Client::WorkflowHandle) }
  let(:version) do
    Fleet::Registry::AgentVersionRecord.new(team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                            bundle_uri: "payments/k8s-alert-triage/abc.tar", plan: Factories.run_plan,
                                            created_at: "2026-10-31T00:00:00Z")
  end
  let(:run_input) do
    event = Factories.trigger_event(dedupe_key: "alert:3f9a")
    launcher.build_run_input(run_id: "run_new", version: version, event: event)
  end

  define_method(:description) do |memo|
    instance_double(Temporalio::Client::WorkflowExecution::Description, memo: memo)
  end

  define_method(:rpc_error) do |code|
    Temporalio::Error::RPCError.new("rpc", code: code, raw_grpc_status: nil)
  end

  describe "#build_run_input" do
    it "takes the plan and bundle from the version, roots lineage at the run, and resolves relative bundles" do
      expect(run_input.plan).to eq(version.plan)
      expect(run_input.trigger.dedupe_key).to eq("alert:3f9a")
      expect(run_input.lineage.root_run_id).to eq("run_new")
      expect(run_input.lineage.depth).to eq(0)
      expect(run_input.bundle_uri).to eq("file:///bundles/payments/k8s-alert-triage/abc.tar")
    end

    it "keeps absolute bundle URIs, and relative ones when no root is configured" do
      event = Factories.trigger_event
      absolute = Fleet::Registry::AgentVersionRecord.from_hash(version.to_h.merge("bundle_uri" => "s3://b/k.tar"))
      expect(launcher.build_run_input(run_id: "r", version: absolute, event: event).bundle_uri).to eq("s3://b/k.tar")
      rootless = described_class.new(client: client)
      expect(rootless.build_run_input(run_id: "r", version: version, event: event).bundle_uri)
        .to eq("payments/k8s-alert-triage/abc.tar")
    end
  end

  describe "#start" do
    before { allow(client).to receive(:start_workflow).and_return(handle) }

    it "starts AgentRunWorkflow with the agent/dedupe workflow id, USE_EXISTING, ALLOW_DUPLICATE, and the input" do
      allow(handle).to receive(:describe).and_return(description({ "run_id" => "run_new" }))
      result = launcher.start(run_input)
      expect(client).to have_received(:start_workflow).with(
        "AgentRunWorkflow", run_input.to_h,
        id: "agent:payments/k8s-alert-triage:alert:3f9a", task_queue: "brain",
        id_conflict_policy: Temporalio::WorkflowIDConflictPolicy::USE_EXISTING,
        id_reuse_policy: Temporalio::WorkflowIDReusePolicy::ALLOW_DUPLICATE,
        memo: { "run_id" => "run_new", "agent" => "payments/k8s-alert-triage", "trigger_id" => "evt_1" }
      )
      expect(result.to_h).to eq("run_id" => "run_new", "workflow_id" => "agent:payments/k8s-alert-triage:alert:3f9a",
                                "started" => true)
    end

    it "reports the existing run when the workflow id was already running" do
      allow(handle).to receive(:describe).and_return(description({ "run_id" => "run_old" }))
      result = launcher.start(run_input)
      expect(result.started).to be(false)
      expect(result.run_id).to eq("run_old")
    end

    it "treats a missing or malformed memo as a fresh start" do
      allow(handle).to receive(:describe).and_return(description(nil), description({ "run_id" => 7 }))
      expect(launcher.start(run_input).started).to be(true)
      expect(launcher.start(run_input).started).to be(true)
    end
  end

  describe "#signal" do
    before { allow(client).to receive(:workflow_handle).with("wf").and_return(handle) }

    it "signals the workflow by id and returns true" do
      allow(handle).to receive(:signal)
      expect(launcher.signal("wf", "trigger_update", { "a" => 1 })).to be(true)
      expect(handle).to have_received(:signal).with("trigger_update", { "a" => 1 })
    end

    it "returns false when the workflow does not exist" do
      allow(handle).to receive(:signal).and_raise(rpc_error(Temporalio::Error::RPCError::Code::NOT_FOUND))
      expect(launcher.signal("wf", "cancel", nil)).to be(false)
    end

    it "re-raises other RPC errors" do
      allow(handle).to receive(:signal).and_raise(rpc_error(Temporalio::Error::RPCError::Code::UNAVAILABLE))
      expect { launcher.signal("wf", "cancel", nil) }.to raise_error(Temporalio::Error::RPCError, "rpc")
    end
  end

  it "exposes the workflow id convention and allowed signal names" do
    expect(described_class.workflow_id(Factories.agent_ref, "k")).to eq("agent:payments/k8s-alert-triage:k")
    expect(described_class::SIGNALS).to eq(%w[human_message approval cancel pause resume trigger_update])
  end
end

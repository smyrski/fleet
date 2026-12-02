# typed: false
# frozen_string_literal: true

require "fleet"
require "fleet/control/rollouts"
require "support/factories"

RSpec.describe Fleet::Control::Rollouts do
  let(:client) { typed_double(Temporalio::Client) }
  let(:handle) { typed_double(Temporalio::Client::ScheduleHandle) }

  it "reads the sweep interval from the environment, 60 seconds by default" do
    expect(described_class.interval_seconds({})).to eq(60)
    expect(described_class.interval_seconds({ "FLEET_ROLLOUT_SWEEP_SECONDS" => " " })).to eq(60)
    expect(described_class.interval_seconds({ "FLEET_ROLLOUT_SWEEP_SECONDS" => "5" })).to eq(5)
    expect { described_class.interval_seconds({ "FLEET_ROLLOUT_SWEEP_SECONDS" => "0" }) }
      .to raise_error(ArgumentError, /positive integer/)
    expect { described_class.interval_seconds({ "FLEET_ROLLOUT_SWEEP_SECONDS" => "x" }) }.to raise_error(ArgumentError)
  end

  it "creates the sweep schedule on the control queue, skipping overlaps" do
    allow(client).to receive(:create_schedule).and_return(handle)
    expect(described_class.ensure_schedule(client, every: 5)).to be(handle)
    expect(client).to have_received(:create_schedule).with("fleet-rollout-sweep",
                                                           kind_of(Temporalio::Client::Schedule)) do |_id, schedule|
      expect(schedule.action.workflow).to eq("RolloutSweepWorkflow")
      expect(schedule.action.task_queue).to eq("control")
      expect(schedule.spec.intervals.map(&:every)).to eq([5])
      expect(schedule.policy.overlap).to eq(Temporalio::Client::Schedule::OverlapPolicy::SKIP)
    end
  end

  it "returns the existing schedule when it already exists" do
    allow(client).to receive(:create_schedule).and_raise(Temporalio::Error::ScheduleAlreadyRunningError)
    allow(client).to receive(:schedule_handle).with("fleet-rollout-sweep").and_return(handle)
    expect(described_class.ensure_schedule(client)).to be(handle)
  end
end

RSpec.describe Fleet::Control::RolloutSweepActivity do
  it "reports what the manager decided" do
    rollout = Fleet::Registry::RolloutRecord.new(id: "ro_1", agent: Factories.agent_ref, stable_bundle_hash: "a",
                                                 candidate_bundle_hash: "b", spec: Fleet::Registry::RolloutSpec.new,
                                                 started_at: "t")
    stats = Fleet::Registry::VersionStats.new(bundle_hash: "a")
    status = Fleet::Rollout::Manager::Status.new(rollout: rollout, stable: stats, candidate: stats, eval_passed: false,
                                                 decision: "rollback", reason: "bad")
    manager = typed_double(Fleet::Rollout::Manager, sweep: [status])
    expect(described_class.new(manager: manager).execute).to eq(
      "decided" => [{ "rollout_id" => "ro_1", "agent" => "payments/k8s-alert-triage", "decision" => "rollback",
                      "reason" => "bad" }]
    )
  end
end

RSpec.describe Fleet::Control::RolloutSweepWorkflow do
  it "runs the sweep activity on the control queue" do
    allow(Temporalio::Workflow).to receive(:execute_activity).and_return({ "decided" => [] })
    expect(described_class.new.execute).to eq("decided" => [])
    expect(Temporalio::Workflow).to have_received(:execute_activity)
      .with("rollout.sweep", {}, hash_including(task_queue: "control", start_to_close_timeout: 60))
  end
end

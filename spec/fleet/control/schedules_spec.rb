# typed: false
# frozen_string_literal: true

require "fleet/control/schedules"

RSpec.describe Fleet::Control::Schedules do
  let(:client) { typed_double(Temporalio::Client) }
  let(:handle) { typed_double(Temporalio::Client::ScheduleHandle) }

  it "creates the reaper schedule every five minutes on the control queue" do
    allow(client).to receive(:create_schedule).and_return(handle)
    expect(described_class.ensure_reaper(client)).to be(handle)
    expect(client).to have_received(:create_schedule).with("fleet-reaper",
                                                           kind_of(Temporalio::Client::Schedule)) do |_id, schedule|
      expect(schedule.action.workflow).to eq("ReaperWorkflow")
      expect(schedule.action.task_queue).to eq("control")
      expect(schedule.spec.intervals.map(&:every)).to eq([300])
      expect(schedule.policy.overlap).to eq(Temporalio::Client::Schedule::OverlapPolicy::SKIP)
    end
  end

  it "returns the existing schedule when it already exists" do
    allow(client).to receive(:create_schedule).and_raise(Temporalio::Error::ScheduleAlreadyRunningError)
    allow(client).to receive(:schedule_handle).with("fleet-reaper").and_return(handle)
    expect(described_class.ensure_reaper(client)).to be(handle)
  end
end

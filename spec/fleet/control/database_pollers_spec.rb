# typed: false
# frozen_string_literal: true

require "fleet/control/database_pollers"
require "support/factories"

RSpec.describe Fleet::Control::DatabasePollers do
  let(:client) { typed_double(Temporalio::Client) }
  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:handles) { Hash.new { |h, id| h[id] = typed_double(Temporalio::Client::ScheduleHandle, delete: nil) } }
  let(:trigger) do
    { "type" => "database", "credential" => "db-ro", "target" => "postgres://replica/payments",
      "query" => "SELECT id, t FROM r WHERE t > :cursor", "cursor" => { "column" => "t" }, "interval" => "2m" }
  end

  define_method(:register) do |name, triggers|
    store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                   team: "payments", name: name, bundle_hash: "sha256:#{name}", bundle_uri: "b.tar",
                                   plan: Factories.run_plan, triggers: triggers, created_at: "2026-11-01T00:00:00Z"
                                 ))
  end

  # A listed schedule as the SDK returns it; `every` nil means the server sent no details.
  define_method(:listed) do |id, every|
    spec = Temporalio::Client::Schedule::Spec.new(
      intervals: [Temporalio::Client::Schedule::Spec::Interval.new(every: every.to_i)]
    )
    schedule = every && instance_double(Temporalio::Client::Schedule::List::Schedule, spec: spec)
    instance_double(Temporalio::Client::Schedule::List::Description, id: id, schedule: schedule)
  end

  before { allow(client).to receive(:schedule_handle) { |id| handles[id] } }

  it "creates missing schedules, updates changed intervals, and deletes stale ones" do
    register("a", [{ "type" => "api" }, trigger])
    register("b", [trigger, trigger.merge("interval" => "5m"), trigger])
    allow(client).to receive(:list_schedules).and_return([
                                                           listed("fleet-dbpoll:payments/b:0", 120),
                                                           listed("fleet-dbpoll:payments/b:1", 60),
                                                           listed("fleet-dbpoll:payments/gone:0", 60),
                                                           listed("fleet-reaper", 300)
                                                         ])
    created = []
    allow(client).to receive(:create_schedule) do |id, schedule|
      # b:1 exists; b:2 exists but is not listed yet (eventually consistent listing)
      raise Temporalio::Error::ScheduleAlreadyRunningError if id.end_with?("b:1", "b:2")

      created << [id, schedule]
    end
    updated = {}
    %w[fleet-dbpoll:payments/b:1 fleet-dbpoll:payments/b:2].each do |id|
      allow(handles[id]).to receive(:update) do |&block|
        updated[id] = block.call(nil).schedule
      end
    end

    result = described_class.sync(client, store)
    expect(result.to_h).to eq("created" => ["fleet-dbpoll:payments/a:1"],
                              "updated" => %w[fleet-dbpoll:payments/b:1 fleet-dbpoll:payments/b:2],
                              "deleted" => ["fleet-dbpoll:payments/gone:0"])
    schedule = created.to_h.fetch("fleet-dbpoll:payments/a:1")
    expect(schedule.action.workflow).to eq("DatabasePollWorkflow")
    expect(schedule.action.args).to eq([{ "team" => "payments", "name" => "a", "index" => 1 }])
    expect([schedule.action.id, schedule.action.task_queue]).to eq(["fleet-dbpoll:payments/a:1-tick", "control"])
    expect(schedule.spec.intervals.map(&:every)).to eq([120])
    expect(schedule.policy.overlap).to eq(Temporalio::Client::Schedule::OverlapPolicy::SKIP)
    expect(updated["fleet-dbpoll:payments/b:1"].spec.intervals.map(&:every)).to eq([300])
  end

  it "treats a listing without schedule details as changed" do
    register("a", [trigger])
    allow(client).to receive(:list_schedules).and_return([listed("fleet-dbpoll:payments/a:0", nil)])
    allow(client).to receive(:create_schedule)
    expect(described_class.sync(client, store).updated).to eq(["fleet-dbpoll:payments/a:0"])
  end

  it "creates the sync schedule once, every minute on control" do
    allow(client).to receive(:create_schedule).and_return(handles["fleet-dbpoll-sync"])
    expect(described_class.ensure_sync(client)).to be(handles["fleet-dbpoll-sync"])
    expect(client).to have_received(:create_schedule).with("fleet-dbpoll-sync", anything) do |_id, schedule|
      expect(schedule.action.workflow).to eq("DatabasePollerSyncWorkflow")
      expect(schedule.spec.intervals.map(&:every)).to eq([60])
    end
    allow(client).to receive(:create_schedule).and_raise(Temporalio::Error::ScheduleAlreadyRunningError)
    expect(described_class.ensure_sync(client)).to be(handles["fleet-dbpoll-sync"])
  end
end

RSpec.describe Fleet::Control::DatabasePollerSyncActivity do
  it "syncs with its client and store" do
    client = typed_double(Temporalio::Client)
    store = Fleet::Registry::MemoryStore.new
    allow(Fleet::Control::DatabasePollers).to receive(:sync).with(client, store)
                                                            .and_return(Fleet::Control::DatabasePollers::SyncResult.new)
    expect(described_class.new(client: client, store: store).execute)
      .to eq("created" => [], "updated" => [], "deleted" => [])
  end
end

RSpec.describe Fleet::Control::DatabasePollerSyncWorkflow do
  it "runs the sync activity on the control queue" do
    allow(Temporalio::Workflow).to receive(:execute_activity).and_return({ "created" => [] })
    expect(described_class.new.execute).to eq("created" => [])
    expect(Temporalio::Workflow).to have_received(:execute_activity)
      .with("dbpoll.sync", {}, hash_including(task_queue: "control"))
  end
end

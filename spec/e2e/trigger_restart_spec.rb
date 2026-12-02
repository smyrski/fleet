# typed: false
# frozen_string_literal: true

require "securerandom"
require "fleet/control/gateway_client"
require "fleet/gateway/launcher"
require "fleet/gateway/queue_message"
require_relative "support/queues"

# A trigger event whose start was never confirmed (design §7.3 step 4, §7.5, §8.8a) against
# the real gateway, control worker, Postgres and Temporal. The crash window is reproduced
# exactly as admission leaves it when the gateway dies between claiming the event's receipt
# and Temporal confirming the start: the `max_usd` reservation and the pending run with its
# receipt are written through the registry store as `Ingress#admitted` writes them
# (`reserve_quota`, then `admit_run`), and no workflow is ever started. The receipt is
# claimed a minute ago, past the gateway's restart lease, and the run is young enough that
# the reaper (grace `FLEET_REAPER_PENDING_GRACE_MS`, two minutes on this stack) leaves it.
#
# The same event then arrives again through the real gateway, as an SQS redelivery picked
# up by the control worker's queue consumer and as a database-poller webhook, and must
# start the workflow for the ORIGINAL run, consume the receipt, and answer every later copy
# as a plain duplicate. A pending run the reaper already closed as orphaned released its
# receipt, so its redelivery starts a fresh run instead.
RSpec.describe "Trigger restart end to end", :e2e do
  include E2E::Queues

  let(:window_ms) { 168 * 3_600_000 } # FLEET_TRIGGER_DEDUPE_HOURS default

  before { fake_llm.load("trigger_restart") }

  define_method(:ref) { |name| Fleet::Contracts::AgentRef.new(team: "e2e", name: name) }

  define_method(:consumer) { |name| "fleet-queue:e2e/#{name}:0" }

  # The event id the gateway derives for a message of `name`'s queue trigger with this key.
  define_method(:queue_event_id) do |name, dedupe_key|
    Fleet::Gateway::QueueMessage.event(ref(name), consumer(name), dedupe_key, "x", {}).id
  end

  define_method(:workflow_id) { |name, dedupe_key| Fleet::Gateway::Launcher.workflow_id(ref(name), dedupe_key) }

  # The pending run admission creates for the event, as `Ingress#pending_run` builds it.
  define_method(:pending_run) do |name, run_id, event_id:, dedupe_key:, started_at:|
    Fleet::Registry::RunRecord.new(
      run_id: run_id, agent: ref(name), bundle_hash: store.find_agent_version(ref(name)).bundle_hash,
      trigger_id: event_id, lineage: Fleet::Contracts::Lineage.new(root_run_id: run_id), status: "pending",
      started_at: started_at, workflow_id: workflow_id(name, dedupe_key), workflow_namespace: "default"
    )
  end

  # The run's `max_usd` reservation, as `Ingress#reserve_quota` takes it.
  define_method(:reserve) do |name, run_id, now|
    amount = store.find_agent_version(ref(name)).plan.budget.max_usd_micros
    expect(store.reserve_quota(agent: ref(name), run_id: run_id, amount_usd_micros: amount, daily_cap_micros: nil,
                               monthly_cap_micros: nil, now: now.iso8601).ok).to be(true)
  end

  # What the gateway had written when it died: the reservation, then the pending run and its
  # receipt (claimed `claimed_ago_ms` ago) under the agent's admission lock. Returns the run id.
  define_method(:crash_window) do |name, event_id:, dedupe_key:, claimed_ago_ms: 60_000, started_ago_s: 0|
    run_id = "run_crash_#{SecureRandom.hex(6)}"
    now = Time.now.utc
    reserve(name, run_id, now)
    record = pending_run(name, run_id, event_id: event_id, dedupe_key: dedupe_key,
                                       started_at: (now - started_ago_s).iso8601)
    claimed_at_ms = (now.to_f * 1000).to_i - claimed_ago_ms
    expect(store.admit_run(record, max_parallel: 10, now_ms: claimed_at_ms, window_ms: window_ms).status)
      .to eq("admitted")
    run_id
  end

  define_method(:receipt) { |event_id| Registry::TriggerReceipt.find_by(event_id: event_id)&.attributes }

  define_method(:runs_of) { |name| Registry::Run.where(team: "e2e", name: name).pluck(:run_id) }

  define_method(:database_gateway) do
    Fleet::Control::GatewayClient.new(url: stack.gateway_url, secret: E2E::Stack::WEBHOOK_SECRETS.fetch("database"))
  end

  define_method(:database_event) do |event_id, dedupe_key|
    { "id" => event_id, "dedupe_key" => dedupe_key, "poller" => "e2e-restart-poller",
      "payload" => { "rows" => [{ "id" => 7, "status" => "exhausted" }] } }
  end

  # Starts one reaper pass on the real control worker and returns its result.
  define_method(:reap) do
    id = "e2e-restart-sweep-#{SecureRandom.hex(6)}"
    temporal.start_workflow("ReaperWorkflow", nil, id: id, task_queue: "control")
    wait_for_workflow(id)
  end

  it "restarts the original run when its queue message is redelivered, then answers copies as duplicates" do
    name = deploy_queue_agent("e2e-queue", "e2e-requeue-#{suffix}")
    dedupe_key = "queue:0:r-1"
    event_id = queue_event_id(name, dedupe_key)
    owner = crash_window(name, event_id: event_id, dedupe_key: dedupe_key)
    expect(receipt(event_id)).to include("run_id" => owner, "consumed_at_ms" => nil)

    send_message('{"order_id":"r-1"}') # the SQS redelivery of the message whose start was lost
    restarted = wait_for_event(name, dedupe_key) { |e| e.reason == "restarted" }
    expect(restarted.run_id).to eq(owner)
    run = wait_for_run(owner)
    expect(run.status).to eq("succeeded")
    expect(wait_for_workflow(workflow_id(name, dedupe_key))["status"]).to eq("succeeded")
    expect(transcript(owner)[1].content).to include("Trigger source: queue", '"order_id": "r-1"')
    expect(receipt(event_id)["consumed_at_ms"]).to be_a(Integer)
    expect(audit_events(owner).map(&:kind)).to include("trigger_restarted")
    expect(runs_of(name)).to eq([owner]) # no second run
    expect(Registry::QuotaEntry.where(run_id: runs_of(name)).count).to eq(1) # nothing reserved again
    wait_for_queue_empty(queue_name)

    send_message('{"order_id":"r-1"}') # a further copy: consumed, so a plain duplicate
    duplicate = wait_for_event(name, dedupe_key) { |e| e.reason == "duplicate_event" }
    expect(duplicate.run_id).to eq(owner)
    wait_for_queue_empty(queue_name)
    expect(runs_of(name)).to eq([owner])
    expect(queue_counts(dlq_name)).to eq([0, 0])
  end

  it "starts a fresh run for a redelivered message whose pending run the reaper already closed" do
    name = deploy_queue_agent("e2e-queue", "e2e-reaped-#{suffix}")
    dedupe_key = "queue:0:r-2"
    event_id = queue_event_id(name, dedupe_key)
    owner = crash_window(name, event_id: event_id, dedupe_key: dedupe_key, claimed_ago_ms: 3_600_000,
                               started_ago_s: 3_600)

    E2E.wait_until(timeout_ms: 60_000, message: "the reaper to close #{owner}") do
      reap
      run_row(owner).status == "failed"
    end
    expect(run_row(owner).outcome.summary).to eq("orphaned: workflow #{workflow_id(name, dedupe_key)} does not exist")
    expect(receipt(event_id)).to be_nil # released with the close

    send_message('{"order_id":"r-2"}')
    fresh = wait_for_event(name, dedupe_key) { |e| e.accepted && e.reason.to_s.empty? && e.run_id != owner }
    expect(wait_for_run(fresh.run_id).status).to eq("succeeded")
    expect(run_row(owner).status).to eq("failed") # never revived
    expect(receipt(event_id)).to include("run_id" => fresh.run_id, "consumed_at_ms" => be_a(Integer))
    wait_for_queue_empty(queue_name)
    expect(runs_of(name)).to contain_exactly(owner, fresh.run_id)
  end

  it "restarts the original run from a database-poller webhook, one of two concurrent copies acting" do
    name = deploy_queue_agent("e2e-queue", "e2e-redb-#{suffix}")
    dedupe_key = "db:restart:#{suffix}"
    event_id = "evt_db_restart_#{suffix}"
    owner = crash_window(name, event_id: event_id, dedupe_key: dedupe_key)

    # Two copies at once (a retried tick racing another replica's): the receipt's row lock
    # lets one take the restart lease; the other is told to retry or, once the first
    # consumed the receipt, that it is a duplicate.
    threads = Array.new(2) do
      Thread.new { database_gateway.deliver(ref(name), database_event(event_id, dedupe_key)) }
    end
    deliveries = threads.map(&:value)
    restarted = deliveries.select { |d| d.body["restarted"] }
    expect(restarted.size).to eq(1)
    expect(restarted.first.status).to eq(200)
    expect(restarted.first.body).to include("run_id" => owner, "duplicate" => true)
    other = (deliveries - restarted).first
    expect([other.status, other.body["error"]]).to eq([503, "start_in_progress"]).or eq([200, nil])

    expect(wait_for_run(owner).status).to eq("succeeded")
    expect(transcript(owner)[1].content).to include("Trigger source: database")
    expect(receipt(event_id)["consumed_at_ms"]).to be_a(Integer)
    expect(runs_of(name)).to eq([owner])

    again = database_gateway.deliver(ref(name), database_event(event_id, dedupe_key))
    expect(again.status).to eq(200)
    expect(again.body).to include("run_id" => owner, "duplicate" => true, "started" => false)
    expect(again.body).not_to have_key("restarted")
    expect(runs_of(name)).to eq([owner])
  end
end

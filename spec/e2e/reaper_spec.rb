# typed: false
# frozen_string_literal: true

require "open3"
require "rbconfig"
require "securerandom"

# The reaper's orphaned-pending path (design §8.7) against the real control worker,
# Postgres, and Temporal. A gateway that dies between admitting a run and launching its
# workflow leaves a `pending` row holding a `max_usd_micros` reservation and a `max_parallel`
# slot. The spec writes such a row straight to Postgres, backdated past the stack's
# pending grace (`FLEET_REAPER_PENDING_GRACE_MS` in `E2E::Stack::FEATURE_ENV`), starts
# `ReaperWorkflow` on the control queue, and checks what the worker wrote. The e2e-reaper
# agent's daily quota fits one reservation, so the orphan blocks the next trigger until
# the reaper settles it.
#
# The reaper finds a run's workflow from the run row (workflow id and namespace, written by
# whoever created the run) or, for older rows, the gateway's trigger_accepted audit. Runs
# started without the gateway (`fleet test --database-url`) have only the row, and a run
# with neither is never closed.
RSpec.describe "Reaper end to end", :e2e do
  let(:agent) { Fleet::Contracts::AgentRef.new(team: "e2e", name: "e2e-reaper") }
  let(:version) { deploy_agent("e2e-reaper") }
  let(:dedupe_window_ms) { 168 * 3_600_000 } # the gateway and reaper default FLEET_TRIGGER_DEDUPE_HOURS
  let(:key) { "reaper-#{SecureRandom.hex(6)}" }

  before { fake_llm.load("reaper") }

  define_method(:record) do |run_id, started_at:, workflow_id: nil|
    Fleet::Registry::RunRecord.new(run_id: run_id, agent: agent, bundle_hash: version.bundle_hash,
                                   trigger_id: "evt_#{run_id}", status: "pending", started_at: started_at,
                                   lineage: Fleet::Contracts::Lineage.new(root_run_id: run_id),
                                   workflow_id: workflow_id, workflow_namespace: workflow_id && "default")
  end

  # The gateway's admission: the run row plus its trigger-event receipt, under the
  # agent's lock. Returns "admitted", "full" or "duplicate".
  define_method(:admit) do |run|
    store.admit_run(run, max_parallel: 1, now_ms: Time.now.to_i * 1000, window_ms: dedupe_window_ms).status
  end

  define_method(:receipt) { |run_id| Registry::TriggerReceipt.find_by(event_id: "evt_#{run_id}") }

  define_method(:reserve) do |run_id|
    store.reserve_quota(agent: agent, run_id: run_id, amount_usd_micros: version.plan.budget.max_usd_micros,
                        daily_cap_micros: nil, monthly_cap_micros: nil, now: Time.now.utc.iso8601)
  end

  # What the gateway writes before it launches: the pending run (admitted an hour ago) naming
  # its workflow on the row (`workflow_id`, as the gateway does now) or only in a
  # trigger_accepted audit (`audited`, as rows from before it did), and its max_usd
  # reservation.
  define_method(:admitted) do |run_id, workflow_id: nil, audited: nil|
    expect(admit(record(run_id, started_at: (Time.now.utc - 3600).iso8601, workflow_id: workflow_id)))
      .to eq("admitted")
    expect(reserve(run_id).ok).to be(true)
    return if audited.nil?

    store.record_audit(Fleet::Registry::AuditEvent.new(run_id: run_id, kind: "trigger_accepted", actor: "gateway",
                                                       detail: { "workflow_id" => audited },
                                                       created_at: Time.now.utc.iso8601))
  end

  # A Running execution of `workflow_id` with the gateway's memo. No worker polls its
  # queue, so it stays Running until the spec terminates it.
  define_method(:unpolled_workflow) do |workflow_id, run_id|
    temporal.start_workflow("AgentRunWorkflow", {}, id: workflow_id, memo: { "run_id" => run_id },
                                                    task_queue: "e2e-reaper-unpolled-#{key}")
  end

  define_method(:terminate_quietly) do |handle|
    handle&.terminate("e2e: cleanup")
  rescue Temporalio::Error::RPCError
    nil # already terminated
  end

  # Starts `count` reaper passes at once on the real control worker and returns their results.
  define_method(:reap) do |count = 1|
    ids = Array.new(count) { "e2e-reaper-sweep-#{SecureRandom.hex(6)}" }
    ids.each { |id| temporal.start_workflow("ReaperWorkflow", nil, id: id, task_queue: "control") }
    ids.map { |id| wait_for_workflow(id) }
  end

  define_method(:entry) { |run_id| Registry::QuotaEntry.find_by(run_id: run_id) }

  define_method(:closed_audits) do |run_id|
    audit_events(run_id).select { |e| e.kind == "reaper.closed_pending" }
  end

  it "closes a pending run with no workflow, settles its reservation once, and frees its slot and quota" do
    run_id = "run_orphan_#{SecureRandom.hex(6)}"
    workflow_id = "agent:#{agent}:#{key}-orphan" # admitted, but the gateway died before starting it
    admitted(run_id, workflow_id: workflow_id)
    probe = record("run_probe_#{SecureRandom.hex(6)}", started_at: Time.now.utc.iso8601)
    expect(admit(probe)).to eq("full") # the orphan holds the only slot
    expect(receipt(run_id)).not_to be_nil
    blocked = gateway.start_run("e2e", "e2e-reaper", { "text" => "blocked" }, dedupe_key: "#{key}-blocked")
    expect(blocked.status).to eq(503)
    expect(blocked.body).to include("error" => "quota_exceeded")

    # Two passes at once: the compare-and-set lets exactly one of them close and settle.
    results = reap(2)
    expect(results.flat_map { |r| r.fetch("closed") }.count(run_id)).to be <= 1
    expect(results.flat_map { |r| r.fetch("errors").keys }).not_to include(run_id)

    run = run_row(run_id)
    expect(run.status).to eq("failed")
    expect(run.finished_at).not_to be_nil
    expect(run.outcome.summary).to eq("orphaned: workflow #{workflow_id} does not exist")
    expect(entry(run_id).attributes).to include("settled" => true, "amount_usd_micros" => 0)
    expect(closed_audits(run_id).size).to eq(1)
    expect(closed_audits(run_id).first.detail).to include("status" => "failed", "spend_usd_micros" => 0,
                                                          "quota_settled" => true, "receipt_released" => true)
    expect(receipt(run_id)).to be_nil # a retry of the event is not reported as a duplicate
    expect(closed_audits(run_id).first.actor).to eq("reaper")

    # The slot is free again (the probe stands in for the next admission, then goes away).
    expect(admit(probe)).to eq("admitted")
    store.update_run(probe.run_id, { status: "canceled", finished_at: Time.now.utc.iso8601 })

    # And so is the quota: the gateway admits and runs the next trigger.
    again = gateway.start_run("e2e", "e2e-reaper", { "text" => "admitted" }, dedupe_key: "#{key}-again")
    expect(again.status).to eq(202)
    expect(wait_for_workflow(again.body.fetch("workflow_id"))["status"]).to eq("succeeded")
  end

  it "prunes trigger receipts older than the dedupe window and keeps newer ones" do
    now_ms = Time.now.to_i * 1000
    stale = "evt_stale_#{SecureRandom.hex(6)}"
    fresh = "evt_fresh_#{SecureRandom.hex(6)}"
    [[stale, now_ms - dedupe_window_ms - 60_000], [fresh, now_ms - 60_000]].each do |event_id, claimed_at_ms|
      Registry::TriggerReceipt.create!("event_id" => event_id, "team" => "e2e", "name" => "e2e-reaper",
                                       "run_id" => "run_#{event_id}", "claimed_at_ms" => claimed_at_ms)
    end

    expect(reap.first.fetch("receipts_pruned")).to be >= 1
    expect(Registry::TriggerReceipt.exists?(event_id: stale)).to be(false)
    expect(Registry::TriggerReceipt.exists?(event_id: fresh)).to be(true)
  ensure
    Registry::TriggerReceipt.where(event_id: fresh).delete_all
  end

  it "leaves no sandbox process or run directory behind once a run finishes" do
    reply = gateway.start_run("e2e", "e2e-reaper", { "text" => "tidy" }, dedupe_key: "#{key}-tidy")
    expect(reply.status).to eq(202)
    expect(wait_for_workflow(reply.body.fetch("workflow_id"))["status"]).to eq("succeeded")
    run_id = reply.body.fetch("run_id")
    started = audit_events(run_id).find { |e| e.kind == "sandbox.started" }
    pid = Integer(started.detail.fetch("sandbox_id").delete_prefix("local:"))
    gone = E2E.wait_until(timeout_ms: 10_000, message: "sandbox #{pid} to exit") do
      Process.kill(0, pid)
      false
    rescue Errno::ESRCH
      true
    end
    expect(gone).to be(true)
    expect(File).not_to exist(File.join(stack.sandbox_root, run_id))
  end

  it "leaves a pending run alone while its audited workflow runs, and closes it once that workflow is gone" do
    run_id = "run_live_#{SecureRandom.hex(6)}"
    workflow_id = "agent:#{agent}:#{key}-live"
    handle = unpolled_workflow(workflow_id, run_id)
    admitted(run_id, audited: workflow_id) # a row from before runs recorded their workflow

    expect(reap.first.fetch("errors")).not_to include(run_id)
    expect(run_row(run_id).status).to eq("pending")
    expect(entry(run_id).attributes).to include("settled" => false, "amount_usd_micros" => 1_000_000)
    expect(closed_audits(run_id)).to be_empty

    handle.terminate("e2e: the workflow is lost without its finally")
    reap
    run = run_row(run_id)
    expect(run.status).to eq("failed")
    expect(run.outcome.summary).to eq("orphaned: workflow #{workflow_id} closed without finishing the run")
    expect(entry(run_id).attributes).to include("settled" => true, "amount_usd_micros" => 0)
    expect(closed_audits(run_id).size).to eq(1)
  ensure
    terminate_quietly(handle)
  end

  it "probes the workflow the run row names when there is no audit, and never closes a run naming none" do
    run_id = "run_row_#{SecureRandom.hex(6)}"
    workflow_id = "agent:#{agent}:#{key}-row"
    handle = unpolled_workflow(workflow_id, run_id)
    admitted(run_id, workflow_id: workflow_id)
    expect(audit_events(run_id)).to be_empty
    unnamed = "run_unnamed_#{SecureRandom.hex(6)}"
    store.create_run(record(unnamed, started_at: (Time.now.utc - 3600).iso8601)) # no workflow id, no audit

    expect(reap.first.fetch("errors").keys).not_to include(run_id, unnamed)
    expect([run_row(run_id).status, run_row(unnamed).status]).to eq(%w[pending pending])
    expect(closed_audits(run_id)).to be_empty

    handle.terminate("e2e: the workflow is lost without its finally")
    reap
    expect(run_row(run_id).status).to eq("failed")
    expect(run_row(run_id).outcome.summary)
      .to eq("orphaned: workflow #{workflow_id} closed without finishing the run")
    expect(entry(run_id).attributes).to include("settled" => true, "amount_usd_micros" => 0)
    expect(run_row(unnamed).status).to eq("pending")
  ensure
    terminate_quietly(handle)
    store.update_run(unnamed, { status: "canceled", finished_at: Time.now.utc.iso8601 }) if unnamed
  end

  # `fleet test --database-url` writes its run to the stack's Postgres, with no gateway and
  # so no trigger_accepted audit, and runs the workflow in a namespace of its own. The
  # overloaded case leaves the workflow in llm.complete's retry backoff; stopping the
  # process there (SIGSTOP) keeps it Running for as long as the spec needs. The spec then
  # makes the row look stuck (pending since an hour ago), as a run whose workflow lost its
  # status update would be.
  it "leaves a fleet test run alone while its workflow runs in its own namespace, then closes it" do
    version # the reaper only looks at agents with an active version
    namespace = "fleet-test-reaper-#{SecureRandom.hex(4)}"
    dir = File.join(E2E::Helpers::AGENTS, "e2e-reaper")
    env = stack.process_env.except("FLEET_MODEL_CONFIG", "RUBYOPT")
    args = ["bin/fleet", "test", dir, "--case", "overloaded", "--json", "--timeout", "600", "--temporal",
            stack.temporal_address, "--namespace", namespace, "--database-url", stack.database_url,
            "--fake-llm", stack.fake_llm_url]
    stdin, output, waiter = Open3.popen2e(env, RbConfig.ruby, *args, chdir: E2E::ROOT)
    stdin.close
    reader = Thread.new { output.read }
    E2E.wait_until(timeout_ms: 90_000, message: "fleet test's first model call at the fake LLM") do
      raise E2E::Error, "fleet test exited early:\n#{reader.value}" unless waiter.alive?

      fake_llm.requests.any?
    end
    Process.kill("STOP", waiter.pid)
    row = Registry::Run.find_by(workflow_namespace: namespace)
    run_id = row.run_id
    workflow_id = row.workflow_id
    expect(workflow_id).to eq("fleet-test:#{agent}:#{run_id}")
    expect(audit_events(run_id).map(&:kind)).not_to include("trigger_accepted")
    store.update_run(run_id, { status: "pending", started_at: (Time.now.utc - 3600).iso8601 })

    expect(reap.first.fetch("errors")).not_to include(run_id)
    expect(run_row(run_id).status).to eq("pending")
    expect(closed_audits(run_id)).to be_empty

    Temporalio::Client.connect(stack.temporal_address, namespace).workflow_handle(workflow_id)
                      .terminate("e2e: the workflow is lost without its finally")
    Process.kill("CONT", waiter.pid)
    expect(waiter.join(60)).not_to be_nil, "fleet test did not exit"
    reap
    run = run_row(run_id)
    expect(run.status).to eq("failed")
    expect(run.outcome.summary).to eq("orphaned: workflow #{workflow_id} closed without finishing the run")
    expect(closed_audits(run_id).size).to eq(1)
  ensure
    if waiter&.alive?
      Process.kill("CONT", waiter.pid)
      Process.kill("TERM", waiter.pid)
    end
    reader&.join(10)
  end
end

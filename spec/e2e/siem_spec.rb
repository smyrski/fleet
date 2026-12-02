# typed: false
# frozen_string_literal: true

# SIEM export end to end (design §16): the control worker streams the Postgres audit trail
# to the fake SIEM collector (lib/fleet/testing/fake_siem.rb). Approvals and denials arrive
# exactly once, as NDJSON records with integer millisecond timestamps and no secrets; while
# the collector is down nothing is lost, and once it is back the held records arrive, once.
RSpec.describe "SIEM export end to end", :e2e do
  before do
    deploy_agent("e2e-approval")
    fake_llm.load("siem_approval")
  end

  define_method(:start_run) do
    reply = gateway.start_run("e2e", "e2e-approval", { "text" => "siem" }, dedupe_key: "siem-#{SecureRandom.hex(4)}")
    expect(reply.status).to eq(202)
    reply.body
  end

  # Waits for the workflow's approval request, then decides it through the run API.
  define_method(:decide) do |run, approved:|
    run_id = run.fetch("run_id")
    request = E2E.wait_until(timeout_ms: 60_000, message: "the approval request of #{run_id}") do
      Registry::Approval.find_by(run_id: run_id)
    end
    gateway.signal(run_id, "approval", { "request_id" => request.request_id, "approved" => approved,
                                         "approver" => "e2e-oncall" })
    expect(wait_for_workflow(run.fetch("workflow_id"))["status"]).to eq("succeeded")
    run_id
  end

  # The SIEM records of a run, once every kind in `kinds` has arrived.
  define_method(:records_for) do |run_id, kinds|
    E2E.wait_until(timeout_ms: 60_000, interval_ms: 500, message: "#{kinds.join(', ')} for #{run_id} at the SIEM") do
      records = fake_siem.events.select { |e| e["run_id"] == run_id }
      records if kinds.all? { |kind| records.any? { |r| r["kind"] == kind } }
    end
  end

  let(:approval_kinds) { %w[approval.requested approval.decided approval_decided] }

  it "delivers approvals and denials exactly once, as records the SIEM can use" do
    approved = decide(start_run, approved: true)
    denied = decide(start_run, approved: false)

    approved_records = records_for(approved, approval_kinds).select { |r| r["category"] == "approval" }
    denied_records = records_for(denied, approval_kinds + ["tool_call"])
    sleep 1 # a few more passes: nothing may arrive twice
    all = fake_siem.events
    expect(all.pluck("id")).to eq(all.pluck("id").uniq)
    expect(all.pluck("id")).to eq(all.pluck("id").sort)

    expect(approved_records.pluck("kind")).to match_array(approval_kinds)
    expect(approved_records.pluck("outcome")).to eq([nil, "approved", "approved"])
    expect(approved_records).to all(include("source" => "fleet"))
    expect(approved_records.pluck("ts_ms")).to all(be_a(Integer))
    decided = approved_records.find { |r| r["kind"] == "approval_decided" }
    expect(decided).to include("actor" => "e2e-oncall")
    expect(decided["detail"]["call"]).to include("name" => "shell", "arguments" => "[redacted]")

    expect(denied_records.pluck("outcome")).to include("denied")
    denials = denied_records.select { |r| r["kind"] == "tool_call" && r["outcome"] == "denied" }
    expect(denials.size).to eq(1)
    expect(denials.first).to include("category" => "policy")
    expect(denials.first["detail"]).to include("status" => "denied", "approval_id" => start_with(denied))
    expect(denials.first["detail"]).to include("name" => "shell", "arguments" => "[redacted]")

    text = JSON.generate(all)
    expect(text).not_to include("echo siem", E2E::Observability::SIEM_TOKEN, "fake-e2e-key")
  end

  it "holds the records while the collector is down and delivers them once it is back" do
    refused_before = fake_siem.refused
    fake_siem.down!
    run_id = decide(start_run, approved: true)
    E2E.wait_until(timeout_ms: 30_000, message: "the exporter to retry against the down collector") do
      fake_siem.refused >= refused_before + 2
    end
    expect(fake_siem.events.select { |e| e["run_id"] == run_id }).to eq([])
    expect(Registry::AuditEvent.where(run_id: run_id, kind: approval_kinds).count).to eq(3)

    fake_siem.up!
    records = records_for(run_id, approval_kinds)
    sleep 1
    delivered = fake_siem.events.select { |e| e["run_id"] == run_id }
    expect(delivered.select { |r| r["category"] == "approval" }.pluck("kind")).to match_array(approval_kinds)
    expect(delivered.pluck("id")).to eq(delivered.pluck("id").uniq)
    expect(records.pluck("id") - delivered.pluck("id")).to eq([])
  ensure
    fake_siem.up!
  end
end

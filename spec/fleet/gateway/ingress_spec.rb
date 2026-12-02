# typed: false
# frozen_string_literal: true

require "logger"
require "stringio"
require "fleet/gateway/ingress"
require "support/factories"

RSpec.describe Fleet::Gateway::Ingress do
  subject(:ingress) do
    described_class.new(store: store, launcher: launcher, max_parallel: 2, logger: Logger.new(log), clock: -> { now })
  end

  define_method(:now) { "2026-10-31T12:00:00Z" }
  define_method(:workflow_id) { "agent:payments/k8s-alert-triage:alert:1" }

  let(:store) { Fleet::Registry::MemoryStore.new }
  let(:launcher) { Fleet::Gateway::Launcher.new(client: instance_double(Temporalio::Client, namespace: "default")) }
  let(:log) { StringIO.new }
  let(:event) { Factories.trigger_event(dedupe_key: "alert:1") }
  let(:version) do
    Fleet::Registry::AgentVersionRecord.new(team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                            bundle_uri: "file:///b.tar", plan: Factories.run_plan, created_at: now)
  end

  define_method(:start_result) do |run_id:, started:|
    Fleet::Gateway::Launcher::StartResult.new(run_id: run_id, workflow_id: workflow_id, started: started)
  end

  define_method(:usage) { store.quota_usage(agent: Factories.agent_ref, now: now) }

  define_method(:stub_start) do |&on_start|
    allow(launcher).to receive(:build_run_input).and_call_original
    allow(launcher).to receive(:start) { |input| on_start.call(input) }
  end

  describe "#accept" do
    it "404s when the agent has no active version" do
      expect { ingress.accept(event) }.to raise_error(Fleet::Gateway::HttpError) { |e| expect(e.status).to eq(404) }
    end

    context "with a registered agent" do
      before { store.register_agent_version(version) }

      it "starts the workflow from the version's plan and answers 202 with the new run" do
        stub_start { |input| start_result(run_id: input.run_id, started: true) }
        outcome = ingress.accept(event)
        expect(outcome.status).to eq(202)
        run_id = outcome.body["run_id"]
        expect(run_id).to start_with("run_")
        expect(outcome.body).to eq("run_id" => run_id, "workflow_id" => workflow_id, "started" => true,
                                   "trigger_id" => "evt_1")
        expect(launcher).to have_received(:start) { |input| expect(input.plan).to eq(version.plan) }
        # max_usd, held until settled
        expect(usage.to_h).to include("daily_usd_micros" => 5_000_000, "reserved_usd_micros" => 5_000_000)
      end

      it "persists the event, a pending run, and the audit trail" do
        stub_start { |input| start_result(run_id: input.run_id, started: true) }
        run_id = ingress.accept(event).body["run_id"]
        run = store.get_run(run_id)
        expect(run.to_h).to include("status" => "pending", "bundle_hash" => "sha256:abc", "trigger_id" => "evt_1",
                                    "started_at" => now, "workflow_id" => workflow_id,
                                    "workflow_namespace" => "default")
        expect(run.lineage.root_run_id).to eq(run_id)
        expect(store.trigger_events.first.to_h).to include("accepted" => true, "run_id" => run_id)
        audit = store.audit_for_run(run_id).first
        expect(audit.kind).to eq("trigger_accepted")
        expect(audit.actor).to eq("user:u1")
        expect(audit.detail).to include("trigger_id" => "evt_1", "workflow_id" => workflow_id,
                                        "bundle_hash" => "sha256:abc", "dedupe_key" => "alert:1")
      end

      it "runs each event on the version a canary routes its dedupe key to, and records the arm" do
        candidate = Fleet::Registry::AgentVersionRecord.from_hash(
          version.to_h.merge("bundle_hash" => "sha256:canary")
        )
        spec = Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: 50)
        rollout = store.releases.deploy(candidate, spec: spec, rollout_id: "ro_ingress", now: now)
        stub_start { |input| start_result(run_id: input.run_id, started: true) }
        wide = described_class.new(store: store, launcher: launcher, max_parallel: 20, logger: Logger.new(log),
                                   clock: -> { now })
        runs = (1..12).map do |i|
          keyed = Factories.trigger_event(id: "evt_#{i}", dedupe_key: "alert:#{i}")
          [keyed.dedupe_key, store.get_run(wide.accept(keyed).body["run_id"])]
        end
        runs.each do |key, run|
          arm = Fleet::Rollout::Router.candidate?(rollout, key) ? "candidate" : "stable"
          expect(run.bundle_hash).to eq(arm == "candidate" ? "sha256:canary" : "sha256:abc")
          expect(store.audit_for_run(run.run_id).first.detail)
            .to include("rollout_id" => "ro_ingress", "rollout_arm" => arm, "bundle_hash" => run.bundle_hash)
        end
        expect(runs.map { |_, run| run.bundle_hash }.uniq).to contain_exactly("sha256:abc", "sha256:canary")
      end

      it "closes the new run as a duplicate when the workflow already belonged to another run" do
        stub_start { start_result(run_id: "run_owner", started: false) }
        outcome = ingress.accept(event)
        expect(outcome.status).to eq(200)
        expect(outcome.body).to include("run_id" => "run_owner", "started" => false)
        duplicate = store.runs_for_agent(Factories.agent_ref).first
        expect(duplicate.status).to eq("canceled")
        expect(duplicate.finished_at).to eq(now)
        expect(duplicate.outcome.summary).to eq("duplicate of run_owner (workflow #{workflow_id})")
        expect(store.trigger_events.first.to_h).to include("run_id" => "run_owner", "reason" => "deduplicated")
        expect(store.audit_for_run(duplicate.run_id).map(&:kind)).to eq(%w[trigger_accepted trigger_deduplicated])
        expect(usage.to_h).to include("daily_usd_micros" => 0, "reserved_usd_micros" => 0)
      end

      it "rejects with 503 and records the event when max_parallel is reached" do
        store.create_run(Factories.run_record(run_id: "r1", status: "running"))
        store.create_run(Factories.run_record(run_id: "r2", status: "waiting_approval"))
        store.create_run(Factories.run_record(run_id: "r3", status: "succeeded"))
        outcome = ingress.accept(event)
        expect(outcome.status).to eq(503)
        expect(outcome.body["error"]).to eq("max_parallel (2) reached for payments/k8s-alert-triage")
        expect(store.trigger_events.first.accepted).to be(false)
        expect(log.string).to include("trigger rejected")
        expect(usage.to_h).to include("daily_usd_micros" => 0, "reserved_usd_micros" => 0) # the reservation is released
      end

      it "lets the version's trigger max_parallel for the event's source narrow the gateway limit, never widen it" do
        triggers = [{ "type" => "api", "concurrency" => { "max_parallel" => 1 } },
                    { "type" => "database", "concurrency" => { "max_parallel" => 9 } }, { "type" => "database" }]
        store.register_agent_version(version.with(triggers: triggers))
        store.create_run(Factories.run_record(run_id: "r1", status: "running"))
        expect(ingress.accept(event).body["error"]).to eq("max_parallel (1) reached for payments/k8s-alert-triage")
        database = Factories.trigger_event(id: "evt_db", source: "database", dedupe_key: "db:1")
        stub_start { |input| start_result(run_id: input.run_id, started: true) }
        expect(ingress.accept(database, trigger_index: 2).status).to eq(202) # the indexed trigger sets none
        expect(ingress.accept(Factories.trigger_event(id: "evt_db2", source: "database"), trigger_index: 1)
          .body["error"]).to eq("max_parallel (2) reached for payments/k8s-alert-triage")
      end

      it "admits a retry of the event after the workflow could not be started" do
        attempts = 0
        stub_start do |input|
          attempts += 1
          raise Temporalio::Error, "connection refused" if attempts == 1

          start_result(run_id: input.run_id, started: true)
        end
        expect { ingress.accept(event) }.to raise_error(Fleet::Gateway::HttpError)
        expect(ingress.accept(event).status).to eq(202)
      end

      it "fails the run and answers 502 when the workflow cannot be started" do
        stub_start { raise Temporalio::Error, "connection refused" }
        expect { ingress.accept(event) }.to raise_error(Fleet::Gateway::HttpError) { |e| expect(e.status).to eq(502) }
        run = store.runs_for_agent(Factories.agent_ref).first
        expect(run.status).to eq("failed")
        expect(run.outcome.summary).to eq("workflow start failed")
        expect(store.audit_for_run(run.run_id).map(&:kind)).to eq(%w[trigger_accepted launch_failed])
        expect(log.string).to include("workflow start failed")
        expect(usage.to_h).to include("daily_usd_micros" => 0, "reserved_usd_micros" => 0)
      end
    end

    context "with quotas" do
      let(:version) do
        plan = Factories.run_plan(quotas: Fleet::Contracts::QuotaSpec.new(daily_usd_micros: 12_000_000,
                                                                          monthly_usd_micros: 100_000_000))
        Fleet::Registry::AgentVersionRecord.new(team: "payments", name: "k8s-alert-triage", bundle_hash: "sha256:abc",
                                                bundle_uri: "file:///b.tar", plan: plan, created_at: now)
      end

      before do
        store.register_agent_version(version)
        stub_start { |input| start_result(run_id: input.run_id, started: true) }
      end

      it "reserves max_usd per run and answers 503 quota_exceeded once the daily quota is spent" do
        expect(ingress.accept(event).status).to eq(202)
        expect(ingress.accept(Factories.trigger_event(id: "evt_2", dedupe_key: "alert:2")).status).to eq(202)
        outcome = ingress.accept(Factories.trigger_event(id: "evt_3", dedupe_key: "alert:3"))
        expect(outcome.status).to eq(503)
        expect(outcome.body).to include(
          "error" => "quota_exceeded", "trigger_id" => "evt_3",
          "reason" => "daily quota $12.000000 exceeded: $10.000000 used, $5.000000 requested"
        )
        expect(outcome.body["usage"]).to include("daily_usd_micros" => 10_000_000, "reserved_usd_micros" => 10_000_000)
        expect(store.trigger_events.last.to_h).to include("accepted" => false,
                                                          "reason" => start_with("quota_exceeded: daily quota"))
        # The refusal is in the audit trail too, for the SIEM (Fleet::Siem), with no run.
        refusal = store.instance_variable_get(:@audit).find { |e| e.kind == "trigger_rejected" }
        expect(refusal.run_id).to be_nil
        expect(refusal.actor).to eq("user:u1")
        expect(refusal.detail).to include("trigger_id" => "evt_3", "agent" => "payments/k8s-alert-triage",
                                          "reason" => start_with("quota_exceeded: daily quota"))
        expect(store.runs_for_agent(Factories.agent_ref).size).to eq(2)
        expect(launcher).to have_received(:start).twice
      end

      it "admits again once a finished run settles below its reservation" do
        first = ingress.accept(event).body["run_id"]
        ingress.accept(Factories.trigger_event(id: "evt_2", dedupe_key: "alert:2"))
        store.update_run(first, { status: "succeeded" })
        store.settle_quota(run_id: first, actual_usd_micros: 250_000)
        expect(ingress.accept(Factories.trigger_event(id: "evt_3", dedupe_key: "alert:3")).status).to eq(202)
        expect(usage.daily_usd_micros).to eq(10_250_000)
      end
    end

    context "with a platform daily cap" do
      subject(:ingress) do
        described_class.new(store: store, launcher: launcher, max_parallel: 5, logger: Logger.new(log),
                            clock: -> { now }, platform_daily_usd_micros: 8_000_000)
      end

      before do
        store.register_agent_version(version)
        stub_start { |input| start_result(run_id: input.run_id, started: true) }
      end

      it "refuses non-critical runs once every agent together reached it, but still starts critical ones" do
        expect(ingress.accept(event).status).to eq(202)
        refused = ingress.accept(Factories.trigger_event(id: "evt_2", dedupe_key: "alert:2"))
        expect(refused.status).to eq(503)
        expect(refused.body["reason"])
          .to eq("platform daily cap $8.000000 exceeded: $5.000000 used, $5.000000 requested")
        critical = Factories.trigger_event(id: "evt_3", dedupe_key: "alert:3", priority: "critical")
        expect(ingress.accept(critical).status).to eq(202)
        expect(usage.platform_daily_usd_micros).to eq(10_000_000)
      end
    end

    context "with team caps" do
      subject(:ingress) do
        described_class.new(store: store, launcher: launcher, max_parallel: 5, logger: Logger.new(log),
                            clock: -> { now }, platform_daily_usd_micros: 100_000_000, team_caps: team_caps)
      end

      let(:team_caps) do
        Fleet::Gateway::TeamCaps.new(teams: { "payments" => Fleet::Gateway::TeamCap.new(
          daily_usd_micros: 8_000_000, monthly_usd_micros: 50_000_000
        ) })
      end
      let(:nightly) { Factories.agent_ref(name: "nightly") }

      define_method(:trigger) do |id, agent: Factories.agent_ref, priority: "normal"|
        ingress.accept(Factories.trigger_event(id: id, dedupe_key: "alert:#{id}", agent: agent, priority: priority))
      end

      before do
        store.register_agent_version(version)
        store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                       team: "payments", name: "nightly", bundle_hash: "sha256:def",
                                       bundle_uri: "file:///n.tar", plan: Factories.run_plan, created_at: now
                                     ))
        stub_start { |input| start_result(run_id: input.run_id, started: true) }
      end

      it "refuses any agent of the team once their runs together reach the cap, and records why" do
        expect(trigger("evt_1").status).to eq(202)
        refused = trigger("evt_2", agent: nightly)
        reason = "team payments daily quota $8.000000 exceeded: $5.000000 used, $5.000000 requested"
        expect(refused.status).to eq(503)
        expect(refused.body).to include("error" => "quota_exceeded", "reason" => reason, "trigger_id" => "evt_2")
        expect(refused.body["usage"]).to include("daily_usd_micros" => 0, "team_daily_usd_micros" => 5_000_000,
                                                 "team_monthly_usd_micros" => 5_000_000)
        expect(refused.error_message).to eq("quota_exceeded: #{reason}")
        expect(store.trigger_events.last.to_h).to include("accepted" => false, "reason" => "quota_exceeded: #{reason}")
        expect(store.runs_for_agent(nightly)).to eq([])
        expect(log.string).to include("trigger rejected trigger_id=evt_2 agent=payments/nightly")
      end

      it "lets a critical trigger past the team cap (and the platform cap) when the team allows it" do
        trigger("evt_1")
        expect(trigger("evt_2", agent: nightly, priority: "critical").status).to eq(202)
        expect(store.team_quota_usage(team: "payments", now: now).daily_usd_micros).to eq(10_000_000)
      end

      it "refuses critical triggers at the team cap too when the team sets critical_bypass: false" do
        cap = Fleet::Gateway::TeamCap.new(daily_usd_micros: 8_000_000, critical_bypass: false)
        strict = Fleet::Gateway::TeamCaps.new(default: cap)
        ingress = described_class.new(store: store, launcher: launcher, max_parallel: 5, logger: Logger.new(log),
                                      clock: -> { now }, team_caps: strict)
        ingress.accept(Factories.trigger_event(id: "evt_1", dedupe_key: "alert:1"))
        critical = Factories.trigger_event(id: "evt_2", dedupe_key: "alert:2", agent: nightly, priority: "critical")
        refused = ingress.accept(critical)
        expect(refused.status).to eq(503)
        expect(refused.body["reason"]).to start_with("team payments daily quota $8.000000 exceeded")
      end

      it "leaves teams without caps alone" do
        other = Factories.agent_ref(team: "infra", name: "reaper")
        store.register_agent_version(Fleet::Registry::AgentVersionRecord.new(
                                       team: "infra", name: "reaper", bundle_hash: "sha256:fed",
                                       bundle_uri: "file:///r.tar", plan: Factories.run_plan, created_at: now
                                     ))
        expect(%w[evt_1 evt_2 evt_3].map { |id| trigger(id, agent: other).status }).to eq([202, 202, 202])
      end
    end
  end

  describe "#accept for a re-sent event" do
    subject(:ingress) do
      described_class.new(store: store, launcher: launcher, max_parallel: 2, logger: Logger.new(log),
                          clock: -> { now }, dedupe_window_ms: 500, clock_ms: -> { clock_ms.first })
    end

    let(:clock_ms) { [1_000] }

    before do
      store.register_agent_version(version)
      stub_start { |input| start_result(run_id: input.run_id, started: true) }
    end

    it "answers 200 with the run it already started and starts nothing, even after that run finished" do
      first = ingress.accept(event).body["run_id"]
      store.update_run(first, { status: "succeeded" })
      outcome = ingress.accept(event)
      expect(outcome.status).to eq(200)
      expect(outcome.body).to eq("run_id" => first, "workflow_id" => workflow_id, "started" => false,
                                 "trigger_id" => "evt_1", "duplicate" => true)
      expect(launcher).to have_received(:start).once
      expect(store.runs_for_agent(Factories.agent_ref).map(&:run_id)).to eq([first])
      expect(store.trigger_events.map(&:to_h)).to contain_exactly(
        include("accepted" => true, "run_id" => first, "reason" => "duplicate_event")
      )
      expect(store.audit_for_run(first).map(&:kind)).to eq(%w[trigger_accepted trigger_duplicate_event])
      expect(usage.to_h).to include("daily_usd_micros" => 5_000_000) # only the first run's reservation counts
      expect(log.string).to include("trigger duplicate trigger_id=evt_1")
    end

    it "starts a new run once the receipt is older than the dedupe window" do
      first = ingress.accept(event).body["run_id"]
      store.update_run(first, { status: "succeeded" })
      clock_ms[0] = 1_500
      expect(ingress.accept(event).status).to eq(202)
      expect(launcher).to have_received(:start).twice
    end
  end

  describe "#accept for a re-sent event whose start was never confirmed" do
    subject(:ingress) do
      described_class.new(store: store, launcher: launcher, max_parallel: 2, logger: Logger.new(log),
                          clock: -> { now }, dedupe_window_ms: 3_600_000, clock_ms: -> { clock_ms.first })
    end

    let(:clock_ms) { [1_000_000] }
    # What kills the gateway between the receipt claim and a confirmed start: not a
    # StandardError, so `launch` does not clean up after it.
    let(:crash) { Class.new(Exception) } # rubocop:disable Lint/InheritException
    let(:starts) { [] }

    before { store.register_agent_version(version) }

    # Admits `event` and dies inside the Temporal start; returns the pending run's id.
    define_method(:crashed_admission) do
      allow(launcher).to receive(:build_run_input).and_call_original
      allow(launcher).to receive(:start) do |input|
        starts << input
        raise crash
      end
      expect { ingress.accept(event) }.to raise_error(crash)
      starts.last.run_id
    end

    define_method(:later) { |ms = Fleet::Gateway::Receipts::LEASE_MS| clock_ms[0] += ms }

    define_method(:audit_kinds) { |run_id| store.audit_for_run(run_id).map(&:kind) }

    define_method(:recording_start) do
      stub_start do |input|
        starts << input
        start_result(run_id: input.run_id, started: true)
      end
    end

    it "restarts the same run from its own version, consumes the receipt, and reserves nothing again" do
      owner = crashed_admission
      store.register_agent_version(version.with(bundle_hash: "sha256:v2", bundle_uri: "file:///v2.tar"))
      later
      recording_start

      outcome = ingress.accept(event)
      expect(outcome.status).to eq(200)
      expect(outcome.body).to eq("run_id" => owner, "workflow_id" => workflow_id, "started" => true,
                                 "trigger_id" => "evt_1", "duplicate" => true, "restarted" => true)
      expect([starts.last.run_id, starts.last.bundle_uri, starts.last.trigger.id])
        .to eq([owner, "file:///b.tar", "evt_1"]) # the run's version, not the newly active one
      expect(store.runs_for_agent(Factories.agent_ref).map(&:run_id)).to eq([owner])
      expect(store.get_run(owner).status).to eq("pending") # its workflow moves it from here
      expect(audit_kinds(owner)).to eq(%w[trigger_accepted trigger_restarted])
      expect(store.trigger_events.map(&:to_h)).to contain_exactly(include("run_id" => owner, "reason" => "restarted"))
      expect(usage.to_h).to include("daily_usd_micros" => 5_000_000, "reserved_usd_micros" => 5_000_000)
      expect(log.string).to include("trigger restarted trigger_id=evt_1")

      later
      again = ingress.accept(event) # consumed: a plain duplicate from now on
      expect(again.body).to include("run_id" => owner, "duplicate" => true)
      expect(again.body).not_to have_key("restarted")
      expect(starts.size).to eq(2)
    end

    it "answers 503 while the admission's own start may still land, without starting anything" do
      owner = crashed_admission
      later(Fleet::Gateway::Receipts::LEASE_MS - 1)
      outcome = ingress.accept(event)
      expect(outcome.status).to eq(503)
      expect(outcome.body).to eq("error" => "start_in_progress", "run_id" => owner, "trigger_id" => "evt_1")
      expect(store.trigger_events.first.to_h).to include("run_id" => owner, "reason" => "start_in_progress")
      expect(starts.size).to eq(1)
      expect(usage.to_h).to include("daily_usd_micros" => 5_000_000) # nothing reserved for the copy
    end

    it "settles the run as a duplicate when another run's execution now owns the dedupe key" do
      owner = crashed_admission
      later
      stub_start { start_result(run_id: "run_other", started: false) }
      outcome = ingress.accept(event)
      expect(outcome.body).to include("run_id" => "run_other", "started" => false, "restarted" => true)
      expect(store.get_run(owner).status).to eq("canceled")
      expect(store.trigger_events.first.to_h).to include("run_id" => "run_other", "reason" => "deduplicated")
      expect(audit_kinds(owner)).to eq(%w[trigger_accepted trigger_deduplicated trigger_restarted])
      expect(usage.to_h).to include("reserved_usd_micros" => 0)
    end

    it "answers 502 and keeps the receipt claimed when the restart fails, so a later copy retries it" do
      owner = crashed_admission
      later
      allow(launcher).to receive(:start).and_raise(IOError, "temporal unavailable")
      expect { ingress.accept(event) }.to raise_error(Fleet::Gateway::HttpError) { |e| expect(e.status).to eq(502) }
      expect(store.get_run(owner).status).to eq("pending")
      expect(audit_kinds(owner)).to eq(%w[trigger_accepted restart_failed])
      expect(log.string).to include("workflow restart failed run_id=#{owner}")
      expect(ingress.accept(event).status).to eq(503) # the failed attempt still holds the lease

      later
      recording_start
      expect(ingress.accept(event).body).to include("run_id" => owner, "restarted" => true)
    end

    it "answers 502 when the run's version is gone" do
      owner = crashed_admission
      later
      allow(store).to receive(:find_agent_version).and_return(nil)
      expect { ingress.accept(event) }.to raise_error(Fleet::Gateway::HttpError)
      expect(store.audit_for_run(owner).last.detail).to include("error" => "ArgumentError")
      expect(log.string).to include("agent version sha256:abc of payments/k8s-alert-triage is gone")
    end

    it "never revives a run that finished without its receipt being consumed" do
      owner = crashed_admission
      store.update_run(owner, { status: "succeeded" })
      later
      expect(ingress.accept(event).body).to include("run_id" => owner, "duplicate" => true, "started" => false)
      expect(starts.size).to eq(1)
    end

    it "admits a new run once the reaper closed the pending one and released its receipt" do
      owner = crashed_admission
      outcome = Fleet::Contracts::RunOutcome.new(status: "failed", summary: "orphaned")
      expect(store.close_orphaned_run(run_id: owner, from_status: "pending", outcome: outcome, finished_at: now,
                                      quiet_since_ms: clock_ms.first).released).to be(true)
      recording_start
      fresh = ingress.accept(event)
      expect(fresh.status).to eq(202)
      expect(fresh.body["run_id"]).not_to eq(owner)
      expect(store.get_run(owner).status).to eq("failed")
    end

    it "lets one of two concurrent copies restart while the other waits, and keeps the reaper off the run" do
      owner = crashed_admission
      later
      entered = Queue.new
      release = Queue.new
      stub_start do |input|
        entered << true
        release.pop
        start_result(run_id: input.run_id, started: true)
      end
      first = Thread.new { ingress.accept(event) }
      entered.pop
      expect(ingress.accept(event).body["error"]).to eq("start_in_progress")
      # The reaper asked Temporal before this restart landed; the lease keeps it from closing.
      outcome = Fleet::Contracts::RunOutcome.new(status: "failed", summary: "orphaned")
      expect(store.close_orphaned_run(run_id: owner, from_status: "pending", outcome: outcome, finished_at: now,
                                      quiet_since_ms: clock_ms.first - 600_000).closed).to be(false)
      release << true
      expect(first.value.body).to include("run_id" => owner, "restarted" => true)
      expect(store.get_run(owner).status).to eq("pending")
    end

    it "answers a copy that raced the admission from the receipt it lost to" do
      owner = crashed_admission
      later
      none = Fleet::Registry::Redelivery.new(status: "none")
      calls = 0
      allow(store).to receive(:redeliver).and_wrap_original do |original, **args|
        (calls += 1) == 1 ? none : original.call(**args)
      end
      recording_start
      expect(ingress.accept(event).body).to include("run_id" => owner, "restarted" => true)
      expect(usage.to_h).to include("daily_usd_micros" => 5_000_000) # the copy's reservation was settled to zero
    end

    it "answers 503 when the receipt it lost to was released again before it could look" do
      owner = crashed_admission
      allow(store).to receive(:redeliver).and_return(Fleet::Registry::Redelivery.new(status: "none"))
      outcome = ingress.accept(event)
      expect(outcome.status).to eq(503)
      expect(outcome.body).to include("error" => "start_in_progress", "run_id" => owner)
    end
  end

  describe "#signal_update" do
    before { store.register_agent_version(version) }

    it "signals trigger_update on the dedupe workflow and records the delivery" do
      allow(launcher).to receive(:signal).and_return(true)
      outcome = ingress.signal_update(event)
      expect(launcher).to have_received(:signal).with(workflow_id, "trigger_update", event.payload)
      expect(outcome.status).to eq(200)
      expect(outcome.body).to eq("workflow_id" => workflow_id, "signaled" => true, "trigger_id" => "evt_1")
      expect(store.trigger_events.first.to_h).to include("accepted" => true, "reason" => "signaled trigger_update")
    end

    it "records an undelivered signal when no workflow is running" do
      allow(launcher).to receive(:signal).and_return(false)
      outcome = ingress.signal_update(event)
      expect(outcome.body["signaled"]).to be(false)
      expect(store.trigger_events.first.reason).to eq("no running workflow for #{workflow_id}")
    end

    it "acknowledges and drops the resolve when the agent's triggers set on_resolve: ignore" do
      store.register_agent_version(version.with(triggers: [{ "type" => "api", "on_resolve" => "ignore" }]))
      allow(launcher).to receive(:signal)
      outcome = ingress.signal_update(event)
      expect(launcher).not_to have_received(:signal)
      expect(outcome.status).to eq(200)
      expect(outcome.body["signaled"]).to be(false)
      expect(store.trigger_events.first.to_h).to include("accepted" => false, "reason" => "on_resolve is ignore")
    end

    it "404s for unknown agents" do
      other = Factories.trigger_event(agent: Factories.agent_ref(name: "nope"))
      expect { ingress.signal_update(other) }.to raise_error(Fleet::Gateway::HttpError)
    end
  end

  describe "#ignore" do
    it "records the event as not accepted with the reason and answers 200 so the sender does not retry" do
      outcome = ingress.ignore(event, "service Search is not in services")
      expect([outcome.status, outcome.body]).to eq([200, { "ignored" => true,
                                                           "reason" => "service Search is not in services",
                                                           "trigger_id" => "evt_1" }])
      expect(store.trigger_events.map(&:to_h)).to contain_exactly(
        include("accepted" => false, "reason" => "service Search is not in services")
      )
      expect(store.runs_for_agent(Factories.agent_ref)).to be_empty
    end
  end

  it "defaults the clock to the wall clock" do
    default = described_class.new(store: store, launcher: launcher, max_parallel: 1, logger: Logger.new(log))
    expect(default).to be_a(described_class)
  end
end

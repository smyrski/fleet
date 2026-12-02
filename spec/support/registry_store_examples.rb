# typed: false
# frozen_string_literal: true

require "fleet"
require "support/factories"

# Behavioral contract every Fleet::Registry::Store implementation must satisfy. The host
# group defines `store`.
RSpec.shared_examples "a registry store" do
  let(:agent) { Factories.agent_ref }
  let(:now) { "2026-10-31T00:00:00Z" }

  define_method(:version) do |hash, active: true|
    Fleet::Registry::AgentVersionRecord.new(team: agent.team, name: agent.name, bundle_hash: hash,
                                            bundle_uri: "file:///#{hash}", plan: Factories.run_plan(bundle_hash: hash),
                                            active: active, created_at: now)
  end

  describe "agent versions" do
    it "round-trips trigger definitions on agent versions" do
      with_triggers = version("sha256:t1").to_h.merge("triggers" => [{ "type" => "api" }])
      rec = Fleet::Registry::AgentVersionRecord.from_hash(with_triggers)
      store.register_agent_version(rec)
      expect(store.find_agent_version(agent).triggers).to eq([{ "type" => "api" }])
    end

    it "registers versions, deactivates the previous active one, and finds by hash or active" do
      store.register_agent_version(version("sha256:v1"))
      store.register_agent_version(version("sha256:v2"))
      store.register_agent_version(version("sha256:v2")) # idempotent
      expect(store.find_agent_version(agent).bundle_hash).to eq("sha256:v2")
      expect(store.find_agent_version(agent, bundle_hash: "sha256:v1").active).to be(false)
      expect(store.active_agent_versions.map(&:bundle_hash)).to eq(["sha256:v2"])
      expect(store.find_agent_version(Factories.agent_ref(name: "other"))).to be_nil
    end

    it "leaves other agents' active versions alone" do
      store.register_agent_version(version("sha256:v1"))
      other = Fleet::Registry::AgentVersionRecord.from_hash(version("sha256:o1").to_h.merge("name" => "other"))
      store.register_agent_version(other)
      expect(store.find_agent_version(agent).active).to be(true)
      expect(store.find_agent_version(Factories.agent_ref(name: "other")).active).to be(true)
    end

    it "does not deactivate others when registering an inactive version" do
      store.register_agent_version(version("sha256:v1"))
      store.register_agent_version(version("sha256:v0", active: false))
      expect(store.find_agent_version(agent).bundle_hash).to eq("sha256:v1")
    end

    it "round-trips the full record including the plan" do
      record = Fleet::Registry::AgentVersionRecord.from_hash(version("sha256:v1").to_h.merge("commit_sha" => "abc"))
      store.register_agent_version(record)
      expect(store.find_agent_version(agent).to_h).to eq(record.to_h)
    end
  end

  describe "trigger events" do
    it "records events idempotently by id" do
      rec = Fleet::Registry::TriggerEventRecord.new(event: Factories.trigger_event, accepted: true,
                                                    run_id: "run_1")
      store.record_trigger_event(rec)
      store.record_trigger_event(rec)
      expect(store.trigger_events.size).to eq(1)
      expect(store.trigger_events.first.to_h).to eq(rec.to_h)
    end

    it "round-trips rejected events with a conversation and labels" do
      event = Factories.trigger_event(
        id: "evt_2", labels: { "severity" => "critical" }, priority: "critical",
        conversation: Fleet::Contracts::Conversation.new(type: "slack_thread", channel: "C1", thread: "1.2")
      )
      rec = Fleet::Registry::TriggerEventRecord.new(event: event, accepted: false, reason: "max_parallel")
      store.record_trigger_event(rec)
      expect(store.trigger_events.map(&:to_h)).to eq([rec.to_h])
    end
  end

  describe "runs" do
    it "creates once, reads, updates, and lists by agent and status" do
      store.create_run(Factories.run_record)
      store.create_run(Factories.run_record(status: "failed")) # ignored, already exists
      expect(store.get_run("run_1").status).to eq("running")
      updated = store.update_run("run_1", { status: "succeeded", spend_usd_micros: 1_500_000 })
      expect(updated.spend_usd_micros).to eq(1_500_000)
      expect(store.runs_for_agent(agent, statuses: ["succeeded"]).map(&:run_id)).to eq(["run_1"])
      expect(store.runs_for_agent(agent, statuses: ["running"])).to be_empty
      expect(store.runs_for_agent(agent).size).to eq(1)
      expect(store.get_run("nope")).to be_nil
    end

    it "raises when updating an unknown run" do
      expect { store.update_run("nope", { status: "x" }) }.to raise_error(KeyError)
    end

    it "round-trips a finished run with an outcome and lineage" do
      outcome = Fleet::Contracts::RunOutcome.new(status: "succeeded", summary: "done", actions_taken: ["x"],
                                                 spend_usd_micros: 250_000, turns: 3, tool_calls: 2)
      record = Factories.run_record(run_id: "run_child", status: "succeeded", finished_at: now, outcome: outcome,
                                    lineage: Factories.lineage(parent_run_id: "run_1", depth: 1),
                                    turns: 3, tool_calls: 2, spend_usd_micros: 250_000, epoch: 1,
                                    workflow_id: "agent:payments/k8s-alert-triage:alert:1",
                                    workflow_namespace: "fleet-test")
      store.create_run(record)
      expect(store.get_run("run_child").to_h).to eq(record.to_h)
      expect(store.runs_for_agent(agent, statuses: %w[succeeded failed]).map(&:run_id)).to eq(["run_child"])
    end

    it "lists a run's children oldest first, and only its direct children" do
      child = lambda do |run_id, parent, depth, started_at|
        Factories.run_record(run_id: run_id, started_at: started_at,
                             lineage: Factories.lineage(root_run_id: "run_1", parent_run_id: parent, depth: depth))
      end
      store.create_run(Factories.run_record)
      store.create_run(child.call("run_1_s2", "run_1", 1, "2026-10-31T00:02:00Z"))
      store.create_run(child.call("run_1_s1", "run_1", 1, "2026-10-31T00:01:00Z"))
      store.create_run(child.call("run_1_s0", "run_1", 1, "2026-10-31T00:01:00Z")) # same start: by run id
      store.create_run(child.call("run_1_s1_s1", "run_1_s1", 2, "2026-10-31T00:03:00Z"))
      expect(store.child_runs("run_1").map(&:run_id)).to eq(%w[run_1_s0 run_1_s1 run_1_s2])
      expect(store.child_runs("run_1_s1").map { |r| [r.run_id, r.lineage.depth] }).to eq([["run_1_s1_s1", 2]])
      expect(store.child_runs("run_1_s2")).to be_empty
    end
  end

  describe "transcript" do
    define_method(:msg) do |id, epoch, seq, **overrides|
      Fleet::Registry::MessageRecord.new(id: id, run_id: "run_1", epoch: epoch, seq: seq, role: "user",
                                         content: id, created_at: now, **overrides)
    end

    it "appends idempotently and orders by epoch then seq, filtering by epoch" do
      store.append_message(msg("b", 0, 2))
      store.append_message(msg("a", 0, 1))
      store.append_message(msg("c", 1, 0))
      store.append_message(msg("a", 0, 1))
      expect(store.messages("run_1").map(&:id)).to eq(%w[a b c])
      expect(store.messages("run_1", epoch: 1).map(&:id)).to eq(["c"])
      expect(store.messages("none")).to eq([])
    end

    it "round-trips tool calls and references" do
      call = Fleet::Contracts::ToolCall.new(id: "c1", name: "shell", arguments: { "cmd" => "ls" })
      record = msg("t", 0, 1, role: "assistant", tool_calls: [call], tool_call_id: "c0", content_ref: "blob:x")
      store.append_message(record)
      expect(store.messages("run_1").map(&:to_h)).to eq([record.to_h])
    end
  end

  describe "tool calls" do
    it "records and finds by idempotency key, replacing on retry" do
      call = Fleet::Contracts::ToolCall.new(id: "c1", name: "shell")
      rec = Fleet::Registry::ToolCallRecord.new(run_id: "run_1", turn: 1, call: call,
                                                idempotency_key: "run_1:1:c1", status: "started", created_at: now)
      store.record_tool_call(rec)
      expect(store.find_tool_call("run_1:1:c1").status).to eq("started")
      decision = Fleet::Contracts::PolicyDecision.new(action: "allow", source: "yaml")
      finished = Fleet::Registry::ToolCallRecord.from_hash(
        rec.to_h.merge("status" => "finished", "result_status" => "ok", "decision" => decision.to_h,
                       "approval_id" => "a1", "duration_ms" => 12, "result_sha256" => "abc",
                       "source" => "mcp", "server" => "k8s", "result_ref" => "blob:r", "credentials_used" => ["k8s"])
      )
      store.record_tool_call(finished)
      expect(store.find_tool_call("run_1:1:c1").to_h).to eq(finished.to_h)
      expect(store.find_tool_call("x")).to be_nil
    end

    it "lists one run's calls by turn" do
      record = lambda do |run_id, turn, id|
        call = Fleet::Contracts::ToolCall.new(id: id, name: "shell")
        store.record_tool_call(Fleet::Registry::ToolCallRecord.new(
                                 run_id: run_id, turn: turn, call: call, idempotency_key: "#{run_id}:#{turn}:#{id}",
                                 status: "finished", created_at: now
                               ))
      end
      record.call("run_1", 2, "b")
      record.call("run_1", 1, "a")
      record.call("run_2", 1, "x")
      expect(store.tool_calls_for_run("run_1").map { |c| c.call.id }).to eq(%w[a b])
      expect(store.tool_calls_for_run("run_3")).to eq([])
    end
  end

  describe "cost" do
    define_method(:cost) do |run_id, turn, micros, created_at: now, **opts|
      Fleet::Registry::CostRecord.new(run_id: run_id, turn: turn, agent: agent, root_run_id: opts.fetch(:root, run_id),
                                      provider: "anthropic", model: opts.fetch(:model, "claude-sonnet-5-5"),
                                      usage: Fleet::Contracts::Usage.new, cost_usd_micros: micros,
                                      created_at: created_at)
    end

    it "sums per run including descendants, per agent since a time, and dedupes by run/turn/model" do
      store.record_cost(cost("run_1", 1, 1_000_000))
      store.record_cost(cost("run_1", 1, 1_500_000)) # replaces
      store.record_cost(cost("run_child", 1, 500_000, root: "run_1"))
      store.record_cost(cost("run_old", 1, 9_000_000, created_at: "2026-01-01T00:00:00Z"))
      expect(store.spend_for_run("run_1")).to eq(2_000_000)
      expect(store.spend_for_run("run_none")).to eq(0)
      expect(store.spend_for_agent(agent, since: "2026-10-01T00:00:00Z")).to eq(2_000_000)
      expect(store.spend_for_agent(Factories.agent_ref(name: "z"), since: "2020-01-01T00:00:00Z")).to eq(0)
    end

    it "sums a mid-tree run's own rows and every descendant's, but not its parent's or siblings'" do
      tree = { "run_mid" => "run_top", "run_leaf" => "run_mid", "run_deep" => "run_leaf", "run_sib" => "run_top" }
      store.create_run(Factories.run_record(run_id: "run_top", lineage: Factories.lineage(root_run_id: "run_top")))
      tree.each_with_index do |(id, parent), depth|
        store.create_run(Factories.run_record(run_id: id, lineage: Factories.lineage(root_run_id: "run_top",
                                                                                     parent_run_id: parent,
                                                                                     depth: depth + 1)))
      end
      { "run_top" => 1, "run_mid" => 20, "run_leaf" => 300, "run_deep" => 4_000, "run_sib" => 50_000 }
        .each { |id, micros| store.record_cost(cost(id, 1, micros, root: "run_top")) }
      expect(store.spend_for_run("run_mid")).to be_an(Integer).and eq(4_320)
      expect(store.spend_for_run("run_leaf")).to eq(4_300)
      expect(store.spend_for_run("run_top")).to eq(54_321)
    end

    # 0.1 USD a thousand times is exactly 100 USD in micros; the same running sum in Float
    # dollars drifts to 99.9999999999986.
    it "sums many small costs to the exact integer" do
      1000.times { |i| store.record_cost(cost("run_many", i + 1, 100_000)) }
      3.times { |i| store.record_cost(cost("run_many", i + 1, 1, model: "tiny")) }
      expect(store.spend_for_run("run_many")).to be_an(Integer).and eq(100_000_003)
      expect(store.spend_for_agent(agent, since: "2026-10-01T00:00:00Z")).to eq(100_000_003)
      expect(Array.new(1000, 0.1).reduce(0.0, :+)).not_to eq(100.0) # what Float USD accumulates
    end
  end

  describe "approvals" do
    it "records and finds approvals, replacing on decision" do
      req = Fleet::Contracts::ApprovalRequest.new(id: "ap1", run_id: "run_1", turn: 1,
                                                  call: Fleet::Contracts::ToolCall.new(id: "c1", name: "shell"),
                                                  reason: "mutating", expires_at: now)
      store.record_approval(Fleet::Registry::ApprovalRecord.new(request: req, created_at: now))
      expect(store.find_approval("ap1").request.reason).to eq("mutating")
      expect(store.find_approval("ap1").decision).to be_nil
      decision = Fleet::Contracts::ApprovalDecision.new(request_id: "ap1", approved: true, approver: "u1")
      decided = Fleet::Registry::ApprovalRecord.new(request: req, decision: decision, created_at: now)
      store.record_approval(decided)
      expect(store.find_approval("ap1").to_h).to eq(decided.to_h)
      expect(store.find_approval("nope")).to be_nil
      other = Fleet::Contracts::ApprovalRequest.new(id: "ap2", run_id: "run_2", turn: 1,
                                                    call: Fleet::Contracts::ToolCall.new(id: "c2", name: "shell"),
                                                    reason: "other", expires_at: now)
      store.record_approval(Fleet::Registry::ApprovalRecord.new(request: other, created_at: now))
      expect(store.approvals_for_run("run_1").map { |a| a.request.id }).to eq(["ap1"])
      expect(store.approvals_for_run("run_none")).to eq([])
    end

    it "decides and renews only an undecided request, so a decision is never lost" do
      call = Fleet::Contracts::ToolCall.new(id: "c1", name: "shell")
      req = Fleet::Contracts::ApprovalRequest.new(id: "ap9", run_id: "run_1", turn: 1, call: call, reason: "r",
                                                  expires_at: "2026-01-01T00:00:00Z")
      store.record_approval(Fleet::Registry::ApprovalRecord.new(request: req, created_at: now))
      renewed = Fleet::Contracts::ApprovalRequest.from_hash(req.to_h.merge("expires_at" => "2026-01-02T00:00:00Z"))
      expect(store.renew_approval(renewed)).to be(true)
      expect(store.find_approval("ap9").request.expires_at).to eq("2026-01-02T00:00:00Z")
      expect(store.find_approval("ap9").created_at).to eq(now)

      first = Fleet::Contracts::ApprovalDecision.new(request_id: "ap9", approved: true, approver: "u1")
      second = Fleet::Contracts::ApprovalDecision.new(request_id: "ap9", approved: false, approver: "u2")
      expect(store.decide_approval(first)).to be(true)
      expect(store.decide_approval(second)).to be(false)
      expect(store.renew_approval(req)).to be(false)
      record = store.find_approval("ap9")
      expect([record.decision.to_h, record.request.expires_at]).to eq([first.to_h, "2026-01-02T00:00:00Z"])

      missing = Fleet::Contracts::ApprovalDecision.new(request_id: "nope", approved: true, approver: "u1")
      expect(store.decide_approval(missing)).to be(false)
      expect(store.renew_approval(Fleet::Contracts::ApprovalRequest.from_hash(req.to_h.merge("id" => "nope"))))
        .to be(false)
    end
  end

  describe "audit and blobs" do
    it "records audit events per run and stores blobs by content hash" do
      event = Fleet::Registry::AuditEvent.new(run_id: "run_1", kind: "run_started", detail: { "a" => 1 },
                                              created_at: now)
      store.record_audit(event)
      store.record_audit(Fleet::Registry::AuditEvent.new(run_id: "run_2", kind: "run_started",
                                                         created_at: now))
      expect(store.audit_for_run("run_1").map(&:to_h)).to eq([event.to_h])
      ref = store.put_blob("hello")
      expect(ref).to start_with("blob:")
      expect(store.put_blob("hello", content_type: "text/plain")).to eq(ref)
      expect(store.get_blob(ref)).to eq("hello")
      expect(store.get_blob("blob:missing")).to be_nil
    end

    it "records a once-per-run audit kind once per run, whoever writes first" do
      thread = lambda do |run_id, ts|
        Fleet::Registry::AuditEvent.new(run_id: run_id, kind: "slack.thread", detail: { "thread" => ts },
                                        created_at: now)
      end
      expect(store.record_audit_once(thread.call("run_1", "1.1"))).to be(true)
      expect(store.record_audit_once(thread.call("run_1", "2.2"))).to be(false)
      expect(store.record_audit_once(thread.call("run_2", "3.3"))).to be(true)
      store.record_audit(Fleet::Registry::AuditEvent.new(run_id: "run_1", kind: "slack.posted", created_at: now))
      expect(store.audit_for_run("run_1").map { |e| [e.kind, e.detail["thread"]] })
        .to eq([["slack.thread", "1.1"], ["slack.posted", nil]])
    end

    it "refuses record_audit_once for other kinds and for events without a run" do
      expect { store.record_audit_once(Fleet::Registry::AuditEvent.new(run_id: "run_1", kind: "x", created_at: now)) }
        .to raise_error(ArgumentError, "x is not a once-per-run audit kind (or the event has no run)")
      expect { store.record_audit_once(Fleet::Registry::AuditEvent.new(kind: "slack.thread", created_at: now)) }
        .to raise_error(ArgumentError)
    end
  end

  describe "quota ledger" do
    define_method(:reserve) do |run_id, amount, daily: 10_000_000, monthly: 100_000_000, **opts|
      store.reserve_quota(agent: opts.fetch(:agent, agent), run_id: run_id, amount_usd_micros: amount,
                          daily_cap_micros: daily, monthly_cap_micros: monthly,
                          now: opts.fetch(:at, "2026-10-31T12:00:00Z"), platform_daily_cap_micros: opts[:platform],
                          team_daily_cap_micros: opts[:team_daily], team_monthly_cap_micros: opts[:team_monthly])
    end

    # The agent's usage; its team's equals its own unless given (the agent is alone in it).
    define_method(:usage) do |daily, monthly, reserved, platform, **team|
      { "daily_usd_micros" => daily, "monthly_usd_micros" => monthly, "reserved_usd_micros" => reserved,
        "team_daily_usd_micros" => team.fetch(:team_daily, daily),
        "team_monthly_usd_micros" => team.fetch(:team_monthly, monthly), "platform_daily_usd_micros" => platform }
    end

    it "reserves, refuses over the daily or monthly cap, and settles to the actual spend" do
      first = reserve("run_1", 4_000_000)
      expect(first.ok).to be(true)
      expect(first.usage.to_h).to eq(usage(0, 0, 0, 0))
      expect(reserve("run_1", 4_000_000).to_h).to include("ok" => true, "reason" => "already reserved")
      expect(reserve("run_2", 4_000_000).ok).to be(true)
      refused = reserve("run_3", 4_000_000)
      expect(refused.ok).to be(false)
      expect(refused.reason)
        .to eq("daily quota $10.000000 exceeded: $8.000000 used, $4.000000 requested")
      expect(refused.usage.to_h).to eq(usage(8_000_000, 8_000_000, 8_000_000, 8_000_000))
      expect(store.settle_quota(run_id: "run_1", actual_usd_micros: 500_000)).to be(true)
      expect(store.settle_quota(run_id: "run_none", actual_usd_micros: 500_000)).to be(false)
      expect(store.quota_usage(agent: agent, now: "2026-10-31T23:00:00Z").to_h)
        .to eq(usage(4_500_000, 4_500_000, 4_000_000, 4_500_000))
      expect(reserve("run_3", 4_000_000).ok).to be(true)
    end

    it "compares a reservation against the cap to the micro" do
      expect(reserve("r1", 9_999_999).ok).to be(true)
      expect(reserve("r2", 2).reason)
        .to eq("daily quota $10.000000 exceeded: $9.999999 used, $0.000002 requested")
      expect(reserve("r3", 1).ok).to be(true) # lands exactly on the cap
    end

    it "windows spend by UTC day and month and applies the monthly cap" do
      reserve("old", 3_000_000, at: "2026-10-01T00:00:00Z")
      reserve("yesterday", 2_000_000, at: "2026-10-30T23:59:59Z")
      expect(store.quota_usage(agent: agent, now: "2026-10-31T00:00:00Z").to_h)
        .to eq(usage(0, 5_000_000, 5_000_000, 0))
      expect(store.quota_usage(agent: agent, now: "2026-11-01T00:00:00Z").to_h)
        .to eq(usage(0, 0, 5_000_000, 0))
      refused = reserve("run_m", 6_000_000, daily: nil, monthly: 10_000_000)
      expect(refused.reason).to eq("monthly quota $10.000000 exceeded: $5.000000 used, $6.000000 requested")
      expect(reserve("run_d", 6_000_000, daily: nil, monthly: nil).ok).to be(true)
      expect(store.quota_usage(agent: Factories.agent_ref(name: "other"), now: "2026-10-31T00:00:00Z").to_h)
        .to eq(usage(0, 0, 0, 6_000_000, team_daily: 6_000_000, team_monthly: 11_000_000))
    end

    it "applies the platform daily cap across every agent's spend" do
      other = Factories.agent_ref(name: "other")
      expect(reserve("a1", 6_000_000, daily: nil, monthly: nil, platform: 10_000_000).ok).to be(true)
      refused = reserve("o1", 6_000_000, daily: nil, monthly: nil, platform: 10_000_000, agent: other)
      expect(refused.ok).to be(false)
      expect(refused.reason).to eq("platform daily cap $10.000000 exceeded: $6.000000 used, $6.000000 requested")
      expect(refused.usage.to_h).to include("daily_usd_micros" => 0, "platform_daily_usd_micros" => 6_000_000)
      expect(reserve("o1", 6_000_000, daily: nil, monthly: nil, agent: other).ok).to be(true) # uncapped (critical)
      expect(reserve("a2", 1_000_000, at: "2026-11-01T00:00:00Z", platform: 10_000_000).ok).to be(true) # new day
    end

    it "caps a team's agents together by day and month, apart from other teams, and names the team" do
      other = Factories.agent_ref(name: "other")
      infra = Factories.agent_ref(team: "infra", name: "reaper")
      caps = { daily: nil, monthly: nil, team_daily: 10_000_000, team_monthly: 15_000_000 }
      expect(reserve("t1", 6_000_000, **caps).ok).to be(true)
      refused = reserve("t2", 5_000_000, agent: other, **caps)
      expect(refused.to_h).to include("ok" => false,
                                      "reason" => "team payments daily quota $10.000000 exceeded: " \
                                                  "$6.000000 used, $5.000000 requested")
      expect(refused.usage.to_h).to eq(usage(0, 0, 0, 6_000_000, team_daily: 6_000_000, team_monthly: 6_000_000))
      expect(reserve("t2", 4_000_000, agent: other, **caps).ok).to be(true) # lands exactly on the daily cap
      expect(reserve("i1", 9_000_000, agent: infra, **caps).ok).to be(true) # another team's own budget

      expect(reserve("t4", 5_000_000, agent: other, **caps, at: "2026-10-31T23:00:00Z").reason)
        .to eq("team payments daily quota $10.000000 exceeded: $10.000000 used, $5.000000 requested")
      store.settle_quota(run_id: "t1", actual_usd_micros: 1_000_000)
      expect(store.team_quota_usage(team: "payments", now: "2026-10-31T23:00:00Z").to_h)
        .to eq("daily_usd_micros" => 5_000_000, "monthly_usd_micros" => 5_000_000)
      expect(reserve("t4", 5_000_000, agent: other, at: "2026-10-31T23:00:00Z", **caps).ok).to be(true)
      monthly = reserve("t5", 6_000_000, **caps, team_daily: nil, at: "2026-10-31T23:30:00Z")
      expect(monthly.reason)
        .to eq("team payments monthly quota $15.000000 exceeded: $10.000000 used, $6.000000 requested")
      expect(reserve("t5", 6_000_000, at: "2026-10-31T23:30:00Z", daily: nil, monthly: nil).ok).to be(true) # bypassed
      expect(store.team_quota_usage(team: "payments", now: "2026-10-31T23:30:00Z").to_h)
        .to eq("daily_usd_micros" => 16_000_000, "monthly_usd_micros" => 16_000_000)
      expect(store.team_quota_usage(team: "nobody", now: "2026-10-31T23:30:00Z").to_h)
        .to eq("daily_usd_micros" => 0, "monthly_usd_micros" => 0)
      expect(reserve("t6", 9_000_000, **caps, at: "2026-11-01T09:00:00Z").ok).to be(true) # a new month and day
    end

    it "checks the agent's quotas before the team's and the team's before the platform's" do
      reserve("a1", 8_000_000, daily: nil, monthly: nil)
      all = { daily: 9_000_000, team_daily: 9_000_000, platform: 9_000_000 }
      expect(reserve("a2", 2_000_000, **all).reason).to start_with("daily quota $9.000000")
      expect(reserve("a2", 2_000_000, **all, daily: nil).reason).to start_with("team payments daily quota $9.000000")
      expect(reserve("a2", 2_000_000, **all, daily: nil, team_daily: nil).reason)
        .to start_with("platform daily cap $9.000000")
    end
  end

  describe "admission" do
    let(:window) { 60_000 }

    # The status of admitting `run_id` for trigger event `event` (default: one per run).
    define_method(:admit) do |run_id, event: "evt_#{run_id}", max: 2, at: 1_000_000, **overrides|
      record = Factories.run_record(run_id: run_id, trigger_id: event, status: "pending", **overrides)
      store.admit_run(record, max_parallel: max, now_ms: at, window_ms: window).to_h
    end

    it "creates the run only while fewer than max_parallel runs are active" do
      expect(admit("r1")).to eq("status" => "admitted")
      expect(admit("r2", status: "waiting_human")).to eq("status" => "admitted")
      expect(admit("r3")).to eq("status" => "full")
      expect(store.get_run("r3")).to be_nil
      expect(admit("r1")["status"]).to eq("admitted") # already exists
      store.update_run("r1", { status: "succeeded" })
      expect(admit("r3")["status"]).to eq("admitted") # its receipt was not kept while full
      expect(store.get_run("r3").status).to eq("pending")
      expect(admit("o1", agent: Factories.agent_ref(name: "other"), max: 1)["status"]).to eq("admitted")
    end

    it "starts at most one run per trigger event inside the window, even after that run finished" do
      expect(admit("r1", event: "evt_x")["status"]).to eq("admitted")
      store.update_run("r1", { status: "succeeded" })
      expect(admit("r2", event: "evt_x", at: 1_059_999)).to eq("status" => "duplicate", "owner_run_id" => "r1")
      expect(store.get_run("r2")).to be_nil
      store.create_run(Factories.run_record(run_id: "busy", status: "running"))
      expect(admit("r3", event: "evt_x", max: 1)["owner_run_id"]).to eq("r1") # duplicate wins over full
      expect(admit("r4", event: "evt_x", at: 1_060_000)["status"]).to eq("admitted") # the receipt expired
      expect(admit("r5", event: "evt_x", at: 1_060_001)["owner_run_id"]).to eq("r4")
    end

    it "releases a receipt only to the run that holds it" do
      admit("r1", event: "evt_x")
      expect(store.release_receipt(event_id: "evt_x", run_id: "other")).to be(false)
      expect(store.release_receipt(event_id: "evt_y", run_id: "r1")).to be(false)
      expect(store.release_receipt(event_id: "evt_x", run_id: "r1")).to be(true)
      store.update_run("r1", { status: "failed" })
      expect(admit("r2", event: "evt_x")["status"]).to eq("admitted")
    end
  end

  describe "trigger receipts as idempotency tokens" do
    let(:window) { 60_000 }
    let(:lease) { 5_000 }

    define_method(:claim) do |run_id, event: "evt_x", at: 1_000_000, workflow_id: "wf-x"|
      record = Factories.run_record(run_id: run_id, trigger_id: event, status: "pending", workflow_id: workflow_id)
      store.admit_run(record, max_parallel: 10, now_ms: at, window_ms: window).status
    end

    define_method(:redeliver) do |at, event: "evt_x", workflow_id: "wf-x"|
      store.redeliver(event_id: event, workflow_id: workflow_id, now_ms: at, window_ms: window, lease_ms: lease).to_h
    end

    define_method(:close) do |run_id, quiet_since_ms:, from: "pending"|
      outcome = Fleet::Contracts::RunOutcome.new(status: "failed", summary: "orphaned")
      store.close_orphaned_run(run_id: run_id, from_status: from, outcome: outcome, finished_at: now,
                               quiet_since_ms: quiet_since_ms).to_h
    end

    it "answers none without a live receipt" do
      expect(redeliver(1_000_000)).to eq("status" => "none")
      claim("r1", at: 1_000_000)
      expect(redeliver(1_060_000)).to eq("status" => "none") # expired
    end

    it "is busy inside the claim's lease, then leases one restart at a time until the receipt is consumed" do
      claim("r1")
      expect(redeliver(1_004_999)).to eq("status" => "busy", "owner_run_id" => "r1") # the admission's start
      expect(redeliver(1_005_000)).to eq("status" => "restart", "owner_run_id" => "r1")
      expect(redeliver(1_009_999)).to eq("status" => "busy", "owner_run_id" => "r1") # that restart's lease
      expect(redeliver(1_010_000)["status"]).to eq("restart") # it died; the next copy takes over
      expect(store.consume_receipt(event_id: "evt_x", run_id: "other", now_ms: 1_010_001)).to be(false)
      expect(store.consume_receipt(event_id: "evt_y", run_id: "r1", now_ms: 1_010_001)).to be(false)
      expect(store.consume_receipt(event_id: "evt_x", run_id: "r1", now_ms: 1_010_001)).to be(true)
      expect(redeliver(1_020_000)).to eq("status" => "duplicate", "owner_run_id" => "r1")
    end

    it "never restarts a run that left pending, is gone, or runs another workflow" do
      claim("r1")
      store.update_run("r1", { status: "running" })
      expect(redeliver(1_030_000)["status"]).to eq("duplicate")
      store.update_run("r1", { status: "succeeded" })
      expect(redeliver(1_030_000)["status"]).to eq("duplicate")
      claim("r2", event: "evt_y")
      expect(redeliver(1_030_000, event: "evt_y", workflow_id: "wf-other")["status"]).to eq("duplicate")
      claim("r3", event: "evt_z", workflow_id: nil)
      expect(redeliver(1_030_000, event: "evt_z")["status"]).to eq("duplicate") # a row naming no workflow
    end

    it "keeps a pending run open while its receipt shows a restart or a confirmed start after the cutoff" do
      claim("r1")
      expect(redeliver(1_010_000)["status"]).to eq("restart")
      expect(close("r1", quiet_since_ms: 1_009_999)["closed"]).to be(false) # restarted after the reaper looked
      expect(redeliver(1_012_000)["status"]).to eq("busy") # the receipt and its lease are intact
      store.consume_receipt(event_id: "evt_x", run_id: "r1", now_ms: 1_012_000)
      expect(close("r1", quiet_since_ms: 1_011_000)["closed"]).to be(false) # confirmed after the reaper looked
      expect(store.get_run("r1").status).to eq("pending")
      expect(close("r1", quiet_since_ms: 1_012_000)).to eq("closed" => true, "settled" => false, "released" => true)
      expect(redeliver(1_013_000)["status"]).to eq("none") # a copy of the event now starts a new run
    end

    it "applies the cutoff to pending runs only" do
      claim("r1")
      store.consume_receipt(event_id: "evt_x", run_id: "r1", now_ms: 1_001_000)
      store.update_run("r1", { status: "running" })
      expect(close("r1", from: "running", quiet_since_ms: 0)["closed"]).to be(true)
    end
  end

  describe "closing an orphaned run" do
    let(:outcome) do
      Fleet::Contracts::RunOutcome.new(status: "failed", summary: "orphaned: no workflow", spend_usd_micros: 250_000)
    end

    define_method(:close) do |run_id, from: "pending"|
      store.close_orphaned_run(run_id: run_id, from_status: from, outcome: outcome, finished_at: "2026-10-31T13:00:00Z")
    end

    define_method(:admit) do |run_id, event: "evt_#{run_id}"|
      record = Factories.run_record(run_id: run_id, trigger_id: event, status: "pending")
      store.admit_run(record, max_parallel: 1, now_ms: 1_000_000, window_ms: 60_000).status
    end

    it "closes only a pending run, settles its reservation and releases its receipt once, and frees its slot" do
      expect(admit("p1")).to eq("admitted")
      store.reserve_quota(agent: agent, run_id: "p1", amount_usd_micros: 5_000_000, daily_cap_micros: nil,
                          monthly_cap_micros: nil, now: "2026-10-31T12:00:00Z")
      expect(admit("p2")).to eq("full")

      expect(close("p1").to_h).to eq("closed" => true, "settled" => true, "released" => true)
      run = store.get_run("p1")
      expect([run.status, run.finished_at, run.spend_usd_micros]).to eq(["failed", "2026-10-31T13:00:00Z", 250_000])
      expect(run.outcome.to_h).to include("status" => "failed", "summary" => "orphaned: no workflow")
      expect(store.quota_usage(agent: agent, now: "2026-10-31T13:00:00Z").to_h)
        .to include("daily_usd_micros" => 250_000, "reserved_usd_micros" => 0)
      expect(admit("p2")).to eq("admitted")
      expect(admit("retry", event: "evt_p1")).to eq("full") # the retried event is no duplicate; p2 holds the slot

      # already closed: no second settle or release
      expect(close("p1").to_h).to eq("closed" => false, "settled" => false, "released" => false)
      expect(close("missing").closed).to be(false)
      store.update_run("p2", { status: "running" })
      expect(close("p2").closed).to be(false)
      expect(store.get_run("p2").status).to eq("running")
    end

    it "closes a run only from the status it was judged in, and never from a closed one" do
      store.create_run(Factories.run_record(run_id: "open", status: "waiting_approval"))
      expect(close("open", from: "running").closed).to be(false)
      expect(close("open", from: "waiting_approval").to_h).to eq("closed" => true, "settled" => false,
                                                                 "released" => false)
      expect(store.get_run("open").status).to eq("failed")
      store.create_run(Factories.run_record(run_id: "done", status: "succeeded"))
      expect(close("done", from: "succeeded").closed).to be(false)
      expect(store.get_run("done").status).to eq("succeeded")
    end

    it "closes a pending run that holds no reservation and no receipt" do
      store.create_run(Factories.run_record(run_id: "bare", status: "pending"))
      expect(close("bare").to_h).to eq("closed" => true, "settled" => false, "released" => false)
    end

    it "keeps a receipt for the run's event that another run holds" do
      expect(admit("owner", event: "evt_shared")).to eq("admitted")
      store.update_run("owner", { status: "succeeded" })
      store.create_run(Factories.run_record(run_id: "loser", trigger_id: "evt_shared", status: "pending"))
      expect(close("loser").released).to be(false)
      record = Factories.run_record(run_id: "again", trigger_id: "evt_shared", status: "pending")
      expect(store.admit_run(record, max_parallel: 1, now_ms: 1_000_000, window_ms: 60_000).to_h)
        .to eq("status" => "duplicate", "owner_run_id" => "owner")
    end
  end

  describe "scanning runs for the reaper" do
    define_method(:add) do |id, status:, started_at: "2026-10-31T12:00:00Z", finished_at: nil|
      store.create_run(Factories.run_record(run_id: id, status: status, started_at: started_at))
      store.update_run(id, { finished_at: finished_at }) if finished_at
    end

    it "pages through active runs by (started_at, run_id)" do
      add("b", status: "running")
      add("a", status: "pending")
      add("c", status: "waiting_human", started_at: "2026-10-31T11:00:00Z")
      add("d", status: "succeeded", started_at: "2026-10-31T10:00:00Z", finished_at: "2026-10-31T10:05:00Z")
      expect(store.active_runs(after: nil, limit: 2).map(&:run_id)).to eq(%w[c a])
      expect(store.active_runs(after: ["2026-10-31T12:00:00Z", "a"], limit: 2).map(&:run_id)).to eq(%w[b])
      expect(store.active_runs(after: ["2026-10-31T12:00:00Z", "b"], limit: 2)).to eq([])
    end

    it "pages through closed runs finished up to a time by (finished_at, run_id)" do
      add("x", status: "failed", finished_at: "2026-10-31T12:10:00Z")
      add("w", status: "succeeded", finished_at: "2026-10-31T12:10:00Z")
      add("v", status: "canceled", finished_at: "2026-10-31T12:20:00Z")
      add("u", status: "running")
      add("t", status: "running", finished_at: "2026-10-31T12:00:00Z") # open, whatever it says
      expect(store.finished_runs(after: nil, through: "2026-10-31T12:15:00Z", limit: 5).map(&:run_id)).to eq(%w[w x])
      expect(store.finished_runs(after: ["2026-10-31T12:10:00Z", "w"], through: "2026-10-31T13:00:00Z", limit: 1)
                  .map(&:run_id)).to eq(%w[x])
    end
  end

  describe "pruning trigger receipts" do
    define_method(:claim) do |run_id, at|
      record = Factories.run_record(run_id: run_id, trigger_id: "evt_#{run_id}", status: "succeeded")
      store.admit_run(record, max_parallel: 100, now_ms: at, window_ms: 60_000)
    end

    define_method(:duplicate?) do |run_id|
      record = Factories.run_record(run_id: "#{run_id}-again", trigger_id: "evt_#{run_id}", status: "pending")
      store.admit_run(record, max_parallel: 100, now_ms: 1_000, window_ms: 1_000_000).status == "duplicate"
    end

    it "deletes receipts claimed at or before the cutoff, oldest first, at most limit at a time" do
      claim("a", 100)
      claim("b", 200)
      claim("c", 300)
      claim("d", 400)
      expect(store.prune_receipts(expired_at_ms: 300, limit: 2)).to eq(2)
      expect(%w[a b c d].map { |id| duplicate?(id) }).to eq([false, false, true, true])
      expect(store.prune_receipts(expired_at_ms: 300, limit: 2)).to eq(1)
      expect(store.prune_receipts(expired_at_ms: 300, limit: 2)).to eq(0)
      expect(duplicate?("d")).to be(true)
    end
  end

  describe "cursors" do
    define_method(:cursor) do |value, **overrides|
      Fleet::Registry::CursorRecord.new(key: "fleet-dbpoll-payments-x-0", value: value, updated_at: now, **overrides)
    end

    it "creates once, then replaces only with the current version" do
      expect(store.get_cursor("fleet-dbpoll-payments-x-0")).to be_nil
      expect(store.put_cursor(cursor("a", version: 7), expected_version: nil)).to be(true)
      expect(store.put_cursor(cursor("b"), expected_version: nil)).to be(false)
      stored = store.get_cursor("fleet-dbpoll-payments-x-0")
      expect(stored.to_h).to eq(cursor("a", version: 0).to_h)
      expect(store.put_cursor(cursor("b", last_fired_at: now), expected_version: 1)).to be(false)
      expect(store.put_cursor(cursor("b", last_fired_at: now), expected_version: 0)).to be(true)
      expect(store.get_cursor("fleet-dbpoll-payments-x-0").to_h)
        .to eq(cursor("b", version: 1, last_fired_at: now).to_h)
      expect(store.put_cursor(cursor(nil), expected_version: 1)).to be(true)
      expect(store.get_cursor("fleet-dbpoll-payments-x-0").value).to be_nil
    end
  end

  describe "rate limits" do
    it "runs an integer token bucket per key with refill carried as a remainder" do
      take = ->(key, ms) { store.take_rate_token(key, per_minute: 2, now_ms: ms) }
      expect(take.call("api", 1_000)).to be(true)
      expect(take.call("api", 1_000)).to be(true)
      expect(take.call("api", 1_000)).to be(false)
      expect(take.call("api", 16_000)).to be(false) # 15s => half a token, carried
      expect(take.call("api", 31_000)).to be(true)  # 30s total => one token
      expect(take.call("api", 31_000)).to be(false)
      expect(take.call("api", 20_000)).to be(false) # clock went backwards: no refill, no error
      expect(take.call("other", 0)).to be(true)
      expect(take.call("api", 1_000_000)).to be(true) # refill caps at capacity
      expect(take.call("api", 1_000_000)).to be(true)
      expect(take.call("api", 1_000_000)).to be(false)
    end
  end
end

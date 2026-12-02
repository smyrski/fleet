# typed: false
# frozen_string_literal: true

require "temporalio/testing"
require "fleet/brain"
require_relative "../../support/factories"

RSpec.describe "Fleet::Brain::Activities subagents" do # rubocop:disable RSpec/DescribeClass
  let(:registry) { Fleet::Registry::MemoryStore.new }
  let(:clock) { -> { Time.utc(2026, 11, 8, 12, 0, 0) } }
  let(:child_agent) { Factories.agent_ref(name: "log-digger") }
  let(:parent_plan) do
    Factories.run_plan(tools: [Factories.tool_schema, Factories.tool_schema(name: "finish", source: "builtin")],
                       subagents: Fleet::Contracts::SubagentSpec.new(enabled: true, allowed: ["log-digger"]))
  end
  let(:parent) do
    Factories.run_input(run_id: "run_p", plan: parent_plan,
                        lineage: Factories.lineage(root_run_id: "run_root", parent_run_id: "run_root", depth: 1))
  end
  let(:binding_key) { "run_p:3:spawn1" }

  define_method(:deploy) do |bundle_uri: "payments/log-digger/abc"|
    plan = Factories.run_plan(agent: child_agent, tools: [Factories.tool_schema],
                              budget: Factories.budget(max_usd_micros: 9_000_000, max_wallclock_seconds: 7200))
    registry.register_agent_version(
      Fleet::Registry::AgentVersionRecord.new(team: "payments", name: "log-digger", bundle_hash: "sha256:child",
                                              bundle_uri: bundle_uri, plan: plan, created_at: "2026-11-01T00:00:00Z")
    )
  end

  define_method(:record_spawn) do |run_id: "run_p", name: "spawn_subagent", action: "allow"|
    decision = action && Fleet::Contracts::PolicyDecision.new(action: action, source: "appa")
    registry.record_tool_call(Fleet::Registry::ToolCallRecord.new(
                                run_id: run_id, turn: 3, idempotency_key: binding_key, status: "started",
                                call: Fleet::Contracts::ToolCall.new(id: "spawn1", name: name), decision: decision,
                                created_at: "2026-11-08T12:00:00Z"
                              ))
  end

  define_method(:prepare_input) do |context: {}|
    Fleet::Workflows::Payloads::SubagentPrepareInput.new(
      parent: parent, child_run_id: "run_p_s1", agent: child_agent, task: "Find the errors", context: context,
      max_usd_micros: 1_000_000, max_wallclock_seconds: 600, spawn_binding: binding_key
    ).to_h
  end

  define_method(:prepare) do |bundle_root: "/srv/bundles"|
    Fleet::Brain::Activities::SubagentPrepare.new(registry: registry, clock: clock, bundle_root: bundle_root)
  end

  describe "subagent.prepare" do
    it "derives the child's input and creates its pending run once" do
      deploy
      record_spawn
      env = Temporalio::Testing::ActivityEnvironment.new
      out = Fleet::Workflows::Payloads::SubagentPrepareOutput.from_hash(env.run(prepare, prepare_input))
      expect(out.workflow_id).to eq("subagent:run_p_s1")
      input = out.run_input
      expect(input.to_h).to include("run_id" => "run_p_s1", "task" => "Find the errors", "quiet" => true,
                                    "bundle_uri" => "file:///srv/bundles/payments/log-digger/abc")
      expect(input.lineage.to_h).to eq({ "root_run_id" => "run_root", "parent_run_id" => "run_p", "depth" => 2,
                                         "spawn_binding" => binding_key })
      expect(input.trigger.to_h).to eq(parent.trigger.to_h)
      expect(input.plan.budget.to_h).to include("max_usd_micros" => 1_000_000, "max_wallclock_seconds" => 600)
      run = registry.get_run("run_p_s1")
      expect(run.to_h).to include("status" => "pending", "bundle_hash" => "sha256:child", "trigger_id" => "evt_1",
                                  "workflow_id" => "subagent:run_p_s1", "started_at" => "2026-11-08T12:00:00Z")
      expect(run.workflow_namespace).to eq("default")
      expect(run.lineage.to_h).to eq(input.lineage.to_h)
      expect(registry.audit_for_run("run_p").map(&:kind)).to eq(["subagent_spawned"])
      expect(registry.audit_for_run("run_p").first.detail)
        .to eq({ "child_run_id" => "run_p_s1", "agent" => "payments/log-digger", "max_usd_micros" => 1_000_000,
                 "spawn_binding" => binding_key })
      expect(registry.audit_for_run("run_p_s1").first.detail)
        .to eq({ "parent_run_id" => "run_p", "depth" => 2, "spawn_binding" => binding_key })

      prepare.execute(prepare_input) # a retry
      expect(registry.audit_for_run("run_p").size).to eq(1)
    end

    it "routes the child by the canary hash of its parent's trigger, and passes the parent's taint on" do
      version = lambda do |hash|
        Fleet::Registry::AgentVersionRecord.new(team: "payments", name: "log-digger", bundle_hash: hash,
                                                bundle_uri: "file:///b/#{hash}", created_at: "2026-11-01T00:00:00Z",
                                                plan: Factories.run_plan(agent: child_agent, bundle_hash: hash))
      end
      spec = Fleet::Registry::RolloutSpec.new
      registry.releases.deploy(version.call("sha256:stable"), spec: spec, rollout_id: "ro_0", now: "t")
      canary = Fleet::Registry::RolloutSpec.new(strategy: "canary", percent: 50)
      rollout = registry.releases.deploy(version.call("sha256:candidate"), spec: canary, rollout_id: "ro_sub", now: "t")
      record_spawn
      input = Fleet::Workflows::Payloads::SubagentPrepareInput.from_hash(
        prepare_input.merge("trust" => "suspicious", "tainted_by" => ["turn 1: web__fetch {}"])
      )
      out = Fleet::Workflows::Payloads::SubagentPrepareOutput.from_hash(prepare.execute(input.to_h))
      arm = Fleet::Rollout::Router.candidate?(rollout, parent.trigger.dedupe_key) ? "candidate" : "stable"
      expect(out.run_input.plan.bundle_hash).to eq("sha256:#{arm}")
      expect(out.run_input.to_h).to include("trust" => "suspicious", "tainted_by" => ["turn 1: web__fetch {}"])
      expect(registry.get_run("run_p_s1").bundle_hash).to eq("sha256:#{arm}")
      expect(registry.audit_for_run("run_p_s1").first.detail)
        .to include("rollout_id" => "ro_sub", "rollout_arm" => arm)
    end

    it "appends the context, keeps an absolute bundle URI and is verbose under a verbose parent" do
      deploy(bundle_uri: "s3://bundles/child.tar")
      record_spawn
      verbose = Fleet::Contracts::RunPlan.from_hash(parent_plan.to_h.merge("subagents" => { "verbose" => true }))
      payload = prepare_input(context: { "pod" => "api-1" })
      payload["parent"]["plan"] = verbose.to_h
      input = Fleet::Workflows::Payloads::SubagentPrepareOutput.from_hash(prepare.execute(payload)).run_input
      expect(input.task).to eq("Find the errors\n\nContext:\n```json\n{\n  \"pod\": \"api-1\"\n}\n```")
      expect(input.bundle_uri).to eq("s3://bundles/child.tar")
      expect(input.quiet).to be(false)
      expect(registry.get_run("run_p_s1").workflow_namespace).to be_nil
    end

    it "resolves relative bundles under FLEET_BUNDLE_ROOT by default" do
      deploy
      record_spawn
      stub_const("ENV", ENV.to_h.merge("FLEET_BUNDLE_ROOT" => "/opt/b"))
      out = prepare(bundle_root: nil).execute(prepare_input)
      expect(out["run_input"]["bundle_uri"]).to eq("file:///opt/b/payments/log-digger/abc")
    end

    it "refuses an agent with no deployed version" do
      record_spawn
      expect { prepare.execute(prepare_input) }
        .to raise_error(Temporalio::Error::ApplicationError, "subagent payments/log-digger has no deployed version")
    end

    {
      "no recorded call" => nil, "another run's call" => { run_id: "run_x" },
      "another tool" => { name: "post_message" }, "a denied call" => { action: "deny" },
      "an undecided call" => { action: nil }
    }.each do |label, recorded|
      it "refuses a binding to #{label}" do
        deploy
        record_spawn(**recorded) if recorded
        expect { prepare.execute(prepare_input) }
          .to raise_error(Temporalio::Error::ApplicationError,
                          /does not name an allowed spawn_subagent call of run run_p/)
        expect(registry.get_run("run_p_s1")).to be_nil
      end
    end
  end

  describe "subagent.collect" do
    let(:collect) { Fleet::Brain::Activities::SubagentCollect.new(registry: registry, clock: clock) }

    define_method(:cost) do |run_id, micros|
      registry.record_cost(Fleet::Registry::CostRecord.new(
                             run_id: run_id, turn: 1, agent: child_agent, root_run_id: "run_root", provider: "p",
                             model: "m", usage: Fleet::Contracts::Usage.new, cost_usd_micros: micros,
                             created_at: "2026-11-08T12:00:00Z"
                           ))
    end

    it "returns a finished child's outcome and its ledger spend, written onto its row" do
      outcome = Fleet::Contracts::RunOutcome.new(status: "succeeded", summary: "3 errors", actions_taken: ["x"],
                                                 spend_usd_micros: 10, trust: "suspicious",
                                                 tainted_by: ["turn 1: web__fetch {}"])
      registry.create_run(Factories.run_record(run_id: "run_p_s1", status: "succeeded", outcome: outcome,
                                               lineage: Factories.lineage(root_run_id: "run_root")))
      cost("run_p_s1", 120_000)
      out = collect.execute({ "run_id" => "run_p_s1" })
      expect(out).to eq({ "status" => "succeeded", "summary" => "3 errors", "actions_taken" => ["x"],
                          "spend_usd_micros" => 120_000, "trust" => "suspicious",
                          "tainted_by" => ["turn 1: web__fetch {}"] })
      expect(registry.get_run("run_p_s1").spend_usd_micros).to eq(120_000)
    end

    it "names the status of a child that ended without an outcome and leaves a current row alone" do
      registry.create_run(Factories.run_record(run_id: "run_p_s1", status: "canceled"))
      allow(registry).to receive(:update_run).and_call_original
      expect(collect.execute({ "run_id" => "run_p_s1" }))
        .to eq({ "status" => "canceled", "summary" => "subagent ended canceled without a summary",
                 "actions_taken" => [], "spend_usd_micros" => 0, "tainted_by" => [] })
      expect(registry).not_to have_received(:update_run)
    end

    it "fails without retries for an unknown run" do
      expect { collect.execute({ "run_id" => "run_nope" }) }
        .to raise_error(Temporalio::Error::ApplicationError, "subagent run run_nope not found")
    end
  end
end

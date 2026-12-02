# typed: false
# frozen_string_literal: true

require "fleet/controller"
require "support/agent_fixture"

RSpec.describe Fleet::Controller::Summary do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:catalog) { Fleet::Controller::Catalog.load(root) }
  let(:introspector) { AgentFixture::FakeIntrospector.new }
  let(:head) { summary_for(AgentFixture::FULL_AGENT) }
  let(:base) { summary_for(AgentFixture::MINIMAL_AGENT, name: "b") }

  after { FileUtils.rm_rf(root) }

  define_method(:summary_for) do |yaml, name: "a"|
    manifest = Fleet::Schema::AgentManifest.load(AgentFixture.write_agent(File.join(root, "agents", name), yaml: yaml),
                                                 repo_root: root)
    plan = Fleet::Controller::Resolver.resolve(manifest, catalog, introspector: introspector)
    described_class.from_plan(manifest, plan)
  end

  # T::Struct#with does not re-serialize nested structs, so rebuild from the hash form.
  define_method(:modify) do |summary, **changes|
    described_class.from_hash(summary.to_h.merge(changes.transform_keys(&:to_s)))
  end

  it "summarizes tools, credentials, budget and triggers in sorted order" do
    expect(head.agent).to eq("payments/full")
    expect(head.tools).to eq(head.tools.sort)
    expect(head.tools_requiring_approval).to eq(%w[loki__label_values notion__create_writeup])
    expect(head.mutating_tools).to eq(%w[notion__create_writeup shell])
    expect(head.mcp_servers).to eq(%w[loki notion scripts])
    expect(head.cli).to eq(%w[grep jq])
    expect(head.credentials.map(&:name)).to eq(%w[github-app k8s-ro k8s-rollback loki-token notion-token
                                                  payments-db-ro])
    expect(head.credentials.map(&:require_approval)).to eq([false, false, true, false, false, false])
    expect(head.budget["max_wallclock_seconds"]).to eq(7200)
    expect(head.triggers).to eq(%w[alertmanager api database schedule slack])
    expect(head.egress).to eq(["loki.internal:443"])
    expect(head.enforcement).to eq("enforce")
    expect(head.to_h["credentials"][2]).to eq({ "name" => "k8s-rollback", "engine" => "kubernetes",
                                                "require_approval" => true })
  end

  describe ".diff" do
    it "reports everything as added against a nil base" do
      diff = described_class.diff(nil, head)
      expect(diff.added_tools).to eq(head.tools)
      expect(diff.removed_tools).to eq([])
      expect(diff.added_credentials.size).to eq(6)
      expect(diff.budget_changes["max_usd_micros"]).to eq([nil, 5_000_000])
      expect(diff.added_triggers.size).to eq(5)
      expect(diff.added_egress).to eq(["loki.internal:443"])
      expect(diff.privilege_increased).to be(true)
      expect(diff.to_h.keys).to include("added_tools", "privilege_increased")
    end

    it "computes removals and budget changes between two versions" do
      diff = described_class.diff(head, base)
      expect(diff.added_tools).to eq([])
      expect(diff.removed_tools).to include("loki__query", "shell", "spawn_subagent")
      expect(diff.removed_credentials.size).to eq(6)
      expect(diff.removed_triggers.size).to eq(5)
      expect(diff.budget_changes).to eq({ "max_usd_micros" => [5_000_000, 1_000_000], "max_turns" => [60, 5],
                                          "max_tool_calls" => [150, 10], "max_wallclock_seconds" => [7200, 600],
                                          "on_exhausted" => %w[stop summarize_and_stop] })
      # Going from enforce to observe relaxes the flow policy, which counts as a privilege increase.
      expect(diff.privilege_increased).to be(true)
      expect(described_class.diff(modify(head, enforcement: "observe"), base).privilege_increased).to be(false)
    end

    it "flags privilege increases for mutating tools, credentials, egress, budget and enforcement" do
      expect(described_class.diff(base, head).privilege_increased).to be(true)
      same = described_class.diff(head, head)
      expect(same.privilege_increased).to be(false)
      expect(same.budget_changes).to eq({})
      bigger = modify(head, budget: head.budget.merge("max_usd_micros" => 10_000_000))
      expect(described_class.diff(head, bigger).privilege_increased).to be(true)
      relaxed = modify(head, enforcement: "observe")
      expect(described_class.diff(head, relaxed).privilege_increased).to be(true)
      renamed = modify(head, budget: head.budget.merge("on_exhausted" => "downgrade_model"))
      expect(described_class.diff(head, renamed).privilege_increased).to be(false)
      more_egress = modify(head, egress: head.egress + ["x.internal:1"])
      expect(described_class.diff(head, more_egress).privilege_increased).to be(true)
      extra = { "name" => "z", "engine" => "kv", "require_approval" => false }
      more_creds = described_class.from_hash(head.to_h.merge("credentials" => head.to_h["credentials"] + [extra]))
      expect(described_class.diff(head, more_creds).privilege_increased).to be(true)
      read_tool = modify(head, tools: head.tools + ["loki__extra"])
      expect(described_class.diff(head, read_tool).privilege_increased).to be(false)
    end
  end
end

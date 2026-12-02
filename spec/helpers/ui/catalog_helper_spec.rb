# typed: false
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Ui::CatalogHelper, type: :helper do
  let(:agent) { Factories.agent_ref }

  define_method(:rollout) do |**overrides|
    Fleet::Registry::RolloutRecord.new(id: "ro_1", agent: agent, stable_bundle_hash: "sha256:v1",
                                       candidate_bundle_hash: "sha256:v2", spec: Fleet::Registry::RolloutSpec.new,
                                       started_at: "2026-11-01T00:00:00Z", **overrides)
  end

  it "renders parts per million as a percentage with integer math" do
    expect(helper.ppm_percent(500_000)).to eq("50%")
    expect(helper.ppm_percent(333_333)).to eq("33.3333%")
    expect(helper.ppm_percent(125_000)).to eq("12.5%")
    expect(helper.ppm_percent(1)).to eq("0.0001%")
    expect(helper.ppm_percent(1_000_000)).to eq("100%")
  end

  it "expands model aliases and leaves other names as written" do
    routes = { "default-smart" => %w[anthropic/a openai/b], "anthropic/a" => ["anthropic/a"] }
    expect(helper.model_route("default-smart", routes)).to eq("default-smart → anthropic/a, openai/b")
    expect(helper.model_route("anthropic/a", routes)).to eq("anthropic/a")
    expect(helper.model_route("unknown", {})).to eq("unknown")
  end

  it "describes rollouts and the canary cell" do
    expect(helper.rollout_outcome(rollout)).to eq("active")
    decided = rollout(status: "rolled_back", actor: "platform", reason: "failure rate up 12 points")
    expect(helper.rollout_outcome(decided)).to eq("rolled back by platform: failure rate up 12 points")
    expect(helper.canary_summary(nil)).to eq("—")
    expect(helper.canary_summary(rollout)).to eq("10% → sha256:v2")
  end

  it "names a subagent in the parent's team or another" do
    expect(helper.subagent_ref("summarizer", "payments").to_s).to eq("payments/summarizer")
    expect(helper.subagent_ref("infra/janitor", "payments").to_s).to eq("infra/janitor")
  end

  it "redacts secrets in settings and URL user-info" do
    expect(helper.redacted_json({})).to eq("—")
    expect(helper.trigger_config({ "type" => "api" })).to eq("—")
    settings = { "api_key" => "x", "urls" => ["https://u:p@h/x", "https://h/y"], "n" => 3 }
    expect(helper.redacted_json(settings))
      .to eq('{"api_key":"[redacted]","urls":["https://[redacted]@h/x","https://h/y"],"n":3}')
    server = Fleet::Contracts::McpServerSpec.new(name: "s", transport: "streamable", url: "http://h/mcp")
    expect(helper.server_location(server)).to eq("http://h/mcp")
  end

  it "joins lists with a placeholder for none" do
    expect(helper.list_or([])).to eq("none")
    expect(helper.list_or([], "—")).to eq("—")
    expect(helper.list_or(%w[a b])).to eq("a, b")
  end
end

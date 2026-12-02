# typed: false
# frozen_string_literal: true

require "fleet/controller/builtins"

RSpec.describe Fleet::Controller::Builtins do
  it "always includes finish, drops unknown names and offers the subagent tools exactly when enabled" do
    names = described_class.schemas(%w[ask_human nope spawn_subagent await_subagents], subagents_enabled: false)
    expect(names.map(&:name)).to eq(%w[ask_human finish])
    with = described_class.schemas(%w[ask_human], subagents_enabled: true).map(&:name)
    expect(with).to eq(%w[ask_human finish spawn_subagent await_subagents])
  end

  it "lists the allowed agents as the spawn_subagent agent enum and documents fan-out" do
    tools = described_class.schemas([], subagents_enabled: true, allowed: %w[log-digger deploy-historian])
    spawn = tools.find { |t| t.name == "spawn_subagent" }
    props = spawn.input_schema["properties"]
    expect(props["agent"]).to include("type" => "string", "enum" => %w[log-digger deploy-historian])
    expect(props.keys).to eq(%w[agent task context budget_usd wait])
    expect(props["wait"]).to include("type" => "boolean", "default" => true)
    expect(spawn.input_schema["required"]).to eq(%w[agent task])
    expect(spawn.description).to include("await_subagents")
    await = tools.find { |t| t.name == "await_subagents" }
    expect(await.input_schema["required"]).to eq([])
    expect(await.input_schema["properties"]["run_ids"]["type"]).to eq("array")
    plain = described_class.schemas([], subagents_enabled: true).find { |t| t.name == "spawn_subagent" }
    expect(plain.input_schema["properties"]["agent"]).not_to have_key("enum")
  end

  it "gives every builtin a description and an object schema" do
    tools = described_class.schemas(described_class::NAMES, subagents_enabled: true)
    expect(tools.map(&:name)).to match_array(described_class::NAMES)
    tools.each do |t|
      expect(t.source).to eq("builtin")
      expect(t.description).not_to be_empty
      expect(t.input_schema["type"]).to eq("object")
    end
    finish = tools.find { |t| t.name == "finish" }
    expect(finish.input_schema["required"]).to eq(%w[status summary])
    expect(finish.input_schema["properties"]["status"]["enum"]).to eq(%w[succeeded failed needs_human])
    expect(finish.input_schema["properties"]).to have_key("actions_taken")
  end
end

# typed: false
# frozen_string_literal: true

require "fleet/controller/prompt"
require "fleet/schema"
require "support/agent_fixture"

RSpec.describe Fleet::Controller::Prompt do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }

  after { FileUtils.rm_rf(root) }

  it "starts with the fixed preamble, lists skills sorted, then the agent body" do
    manifest = Fleet::Schema::AgentManifest.load(AgentFixture.write_agent(File.join(root, "a")), repo_root: root)
    prompt = described_class.build(manifest)
    expect(prompt).to start_with(described_class::PREAMBLE)
    expect(prompt).to include("Available skills:\n- `kubernetes-basics`: Shared k8s basics.\n- `one`: The first skill.")
    expect(prompt).to end_with("# Agent instructions\n\nYou triage things.\n\n## Procedure\n1. Look.")
    expect(prompt).not_to include("---\nname:")
  end

  it "says when no skills are available" do
    manifest = Fleet::Schema::AgentManifest.load(
      AgentFixture.write_agent(File.join(root, "m"), yaml: AgentFixture::MINIMAL_AGENT, instructions: "Hi\n")
    )
    expect(described_class.build(manifest)).to include("No skills are available to this agent.")
  end

  it "reads the agent's own instructions back out of a built prompt" do
    manifest = Fleet::Schema::AgentManifest.load(AgentFixture.write_agent(File.join(root, "a")), repo_root: root)
    expect(described_class.instructions(described_class.build(manifest)))
      .to eq("You triage things.\n\n## Procedure\n1. Look.")
    expect(described_class.instructions("  Plain prompt.\n")).to eq("Plain prompt.")
    expect(described_class.instructions("")).to eq("")
  end
end

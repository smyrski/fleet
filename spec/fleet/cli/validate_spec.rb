# typed: false
# frozen_string_literal: true

require "fleet/cli"
require "support/agent_fixture"

RSpec.describe Fleet::CLI::Validate do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:dir) { AgentFixture.write_agent(File.join(root, "agents", "full")) }

  before do
    allow(Fleet::Controller::ScriptIntrospector).to receive(:new).and_return(AgentFixture::FakeIntrospector.new)
  end

  after { FileUtils.rm_rf(root) }

  it "prints usage without an agent dir" do
    expect { expect(described_class.new.run([])).to eq(2) }.to output(/usage: fleet validate/).to_stderr
  end

  it "validates the example agent against the built-in catalog" do
    expect { expect(described_class.new.run([AgentFixture::EXAMPLE_DIR])).to eq(0) }
      .to output(%r{OK   payments/k8s-alert-triage.*warning.*tools:.*credentials:.*budget:.*triggers:}m).to_stdout
  end

  it "prints no approval line for an agent whose tools need none" do
    hello = File.expand_path("../../../examples/hello", __dir__)
    expect { expect(described_class.new.run([hello])).to eq(0) }
      .to output(satisfy { |out| out.start_with?("OK   demo/hello") && !out.include?("approval:") }).to_stdout
  end

  it "detects the agents repo root and prints the summary with approvals" do
    expect { expect(described_class.new.run([dir])).to eq(0) }
      .to output(%r{OK   payments/full\n.*approval:\s+loki__label_values, notion__create_writeup}m).to_stdout
  end

  it "prints errors and exits 1 for an invalid agent" do
    File.write(File.join(dir, "agent.md"), "")
    expect { expect(described_class.new.run([dir, "--catalog", root])).to eq(1) }
      .to output(%r{FAIL payments/full\n  error    agent.md: instructions are empty}).to_stdout
  end

  it "prints only the schema errors when the document does not load" do
    File.write(File.join(dir, "agent.yaml"), "kind: Agent\n")
    expect { expect(described_class.new.run([dir])).to eq(1) }
      .to output(%r{\AFAIL #{Regexp.escape(dir)}\n(  error    #/: .*\n)+\z}).to_stdout
    json = satisfy do |s|
      JSON.parse(s).slice("ok", "summary", "diff") == { "ok" => false, "summary" => nil, "diff" => nil }
    end
    expect { expect(described_class.new.run([dir, "--json"])).to eq(1) }.to output(json).to_stdout
  end

  it "prints no additions when the base is identical" do
    expect { expect(described_class.new.run([dir, "--base", dir])).to eq(0) }
      .to output(/triggers:.*\n\z/).to_stdout
  end

  it "diffs against a base directory and flags privilege increases" do
    base = AgentFixture.write_agent(File.join(root, "agents", "base"), yaml: AgentFixture::MINIMAL_AGENT,
                                                                       instructions: "# Hi\n")
    expect { expect(described_class.new.run([dir, "--base", base])).to eq(0) }
      .to output(/added tools:.*loki__query.*\n  added creds:.*github-app.*\n  PRIVILEGE INCREASED/m).to_stdout
  end

  it "emits JSON with the diff" do
    json = satisfy do |s|
      data = JSON.parse(s)
      data["ok"] == true && data["summary"]["agent"] == "payments/full" &&
        data["diff"]["privilege_increased"] == true && data["errors"] == []
    end
    expect { expect(described_class.new.run([dir, "--json"])).to eq(0) }.to output(json).to_stdout
  end

  it "reports catalog errors" do
    AgentFixture.write_repo_root(root, tool_yaml: { "kind" => "Tool" }, tool_name: "bad")
    expect { expect(described_class.new.run([dir, "--catalog", root])).to eq(1) }
      .to output(/catalog error: .*not a valid tool entry/).to_stderr
  end
end

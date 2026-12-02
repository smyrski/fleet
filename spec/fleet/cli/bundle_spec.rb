# typed: false
# frozen_string_literal: true

require "open3"
require "fleet/cli"
require "support/agent_fixture"

RSpec.describe Fleet::CLI::Bundle do
  let(:root) { AgentFixture.write_repo_root(AgentFixture.tmpdir) }
  let(:dir) { AgentFixture.write_agent(File.join(root, "agents", "full")) }
  let(:out) { File.join(root, "out") }

  before do
    allow(Fleet::Controller::ScriptIntrospector).to receive(:new).and_return(AgentFixture::FakeIntrospector.new)
    allow(Open3).to receive(:capture2e).and_return(["abc\n",
                                                    instance_double(Process::Status, success?: true, exitstatus: 0)])
  end

  after { FileUtils.rm_rf(root) }

  it "prints usage without an agent dir or --out" do
    expect { expect(described_class.new.run(["--out", out])).to eq(2) }.to output(/usage: fleet bundle/).to_stderr
    expect { expect(described_class.new.run([dir])).to eq(2) }.to output(/usage: fleet bundle/).to_stderr
  end

  it "validates, builds and prints the hash and path" do
    expect { expect(described_class.new.run([dir, "--out", out, "--catalog", root])).to eq(0) }
      .to output(%r{\Asha256:[0-9a-f]{64} #{Regexp.escape(out)}/[0-9a-f]{64}\.tar\.gz\n\z}).to_stdout
    expect(Dir.glob(File.join(out, "*.tar.gz")).size).to eq(1)
  end

  it "refuses to build an invalid agent" do
    File.write(File.join(dir, "agent.md"), "")
    expect { expect(described_class.new.run([dir, "--out", out])).to eq(1) }
      .to output(/error agent.md: instructions are empty/).to_stderr
    expect(File.exist?(out)).to be(false)
  end

  it "reports catalog and build errors" do
    AgentFixture.write_repo_root(root, tool_yaml: "a: [oops\n", tool_name: "bad")
    expect { expect(described_class.new.run([dir, "--out", out])).to eq(1) }.to output(/bundle error:/).to_stderr
    FileUtils.rm_rf(File.join(root, "tools", "bad"))
    allow(Fleet::Controller::Bundle).to receive(:build)
      .and_raise(Fleet::Controller::ScriptIntrospector::Error, "flaky")
    expect { expect(described_class.new.run([dir, "--out", out])).to eq(1) }.to output(/bundle error: flaky/).to_stderr
  end
end
